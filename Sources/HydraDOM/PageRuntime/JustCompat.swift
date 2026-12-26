// JustCompat.swift — HOST-07 (JeffJS JUST_PORT.md): the JeffJS names the app's call sites use, over Just's public
// embedding API (JustRuntime / JustContext / JustValue), so code written against JeffJS's runtime/context/value API
// builds against Just unchanged. Selected by the compile-time condition HYDRADOM_ENGINE_JUST (off by default: the
// `HydraJS*` aliases below name JeffJS, and nothing in the app calls into this file unless the flag is on).
//
// Ownership: JeffJS's rules, which are Just's (D52), so nothing is translated:
//   * every value a function here returns is owned (retain-on-return): free it with `freeValue()`. That includes
//     `getGlobalObject()` (Just's `global` is borrowed, so it is retained here) and `getException()`;
//   * arguments are borrowed, except `setPropertyStr` / `setPropertyUint32` / `definePropertyValue` / `setPropertyFunc`,
//     which consume the value (as in JeffJS);
//   * a host function's `args` are borrowed for the call; return `args[i].dupValue()` to hand one back.
//
// Values without a context: JeffJS frees, dups and builds values with no context in hand (`v.freeValue()`,
// `.newFloat64(d)`, `.undefined`). Just needs the heap for a free, so:
//   * immediates (`.undefined`, `.null`, `.JS_TRUE`, `.exception`, numbers) come from one process-wide constants
//     context (`JustCompat.constants`, made once; its `number`/`bool`/`retain` touch no heap state);
//   * `freeValue()` releases through the thread's current compat context: the last context this thread used through
//     an adapter entry point (`eval(input:…)`, `getGlobalObject()`, `callFunction`, a host function's entry, or an
//     explicit `JustCompat.bind(ctx)`). Freeing a heap value on a thread with no bound context is a bug: it traps
//     in Debug and leaks in Release.
//
// Not adapted (the call sites keep JeffJS or move in HOST-08..13): atoms (`findAtom`/`freeAtom`/`dupAtom`, every
// `…(atom:)` overload: Just's atoms are internal), `JeffJSObject` access (`toObject()`, `propValues`, class IDs,
// payloads), lazy/hidden property hooks, bytecode (`evalPrecompiled`, `.jfbc`), stack capture, array buffers,
// `setMemoryLimit` (Just takes `JustOptions.memoryLimit` at runtime creation), the JeffJS DOM bridges.

import Foundation
import Just

// MARK: - Engine selection

/// JeffJS's `JS_EVAL_TYPE_GLOBAL` (Core/JeffJSConstants.swift), which the HydraDOM package (no JeffJS engine) lacks.
nonisolated let JS_EVAL_TYPE_GLOBAL: Int = 0

typealias HydraJSRuntime = JustRuntime
typealias HydraJSContext = JustContext
typealias HydraJSValue = JustValue
nonisolated let rnJSEngineName = "Just"

/// JeffJS's native function shape (`JeffJSNativeFunc`): args borrowed, result owned.
typealias JustCompatNativeFunc = (_ ctx: JustContext, _ thisVal: JustValue, _ args: [JustValue]) -> JustValue

// MARK: - Thread binding and immediates

nonisolated final class JustCompatSlot { weak var ctx: JustContext? }

nonisolated enum JustCompat {
    /// Immediates of every heap (no cells): built once from a private runtime that is never torn down.
    struct Constants {
        let ctx: JustContext
        let undefined: JustValue, null: JustValue, trueValue: JustValue, falseValue: JustValue, exception: JustValue
    }
    static let constants: Constants = {
        let rt = JustRuntime()
        let c = rt.newContext()
        let exception = c.throw(c.undefined)   // the `.exception` marker; the pending undefined is taken at once
        c.release(c.takeException())
        return Constants(ctx: c, undefined: c.undefined, null: c.null, trueValue: c.bool(true), falseValue: c.bool(false),
                         exception: exception)
    }()

    private static let key: pthread_key_t = {
        var k = pthread_key_t()
        pthread_key_create(&k) { p in Unmanaged<JustCompatSlot>.fromOpaque(p).release() }
        return k
    }()

    private static var slot: JustCompatSlot {
        if let p = pthread_getspecific(key) { return Unmanaged<JustCompatSlot>.fromOpaque(p).takeUnretainedValue() }
        let s = JustCompatSlot()
        pthread_setspecific(key, Unmanaged.passRetained(s).toOpaque())
        return s
    }

    /// Makes `ctx` the context this thread's context-free calls (`freeValue()`, `isFunction`) go through.
    static func bind(_ ctx: JustContext) {
        let s = slot
        if s.ctx !== ctx { s.ctx = ctx }
    }

    /// The thread's current compat context, if it is still alive.
    static var current: JustContext? { slot.ctx }

    /// `true` for values that own a heap cell (`freeValue` needs a context for them).
    @inline(__always) static func isCell(_ v: JustValue) -> Bool {
        switch v.kind {
        case .object, .string, .symbol, .bigint: return true
        default: return false
        }
    }
}

// MARK: - Values (JeffJSValue names)

nonisolated extension JustValue {
    static var undefined: JustValue { JustCompat.constants.undefined }
    static var JS_UNDEFINED: JustValue { JustCompat.constants.undefined }
    static var null: JustValue { JustCompat.constants.null }
    static var exception: JustValue { JustCompat.constants.exception }
    static var JS_TRUE: JustValue { JustCompat.constants.trueValue }
    static var JS_FALSE: JustValue { JustCompat.constants.falseValue }
    static var JS_NAN: JustValue { JustCompat.constants.ctx.number(Double.nan) }

    static func newInt32(_ v: Int32) -> JustValue { JustCompat.constants.ctx.number(Int(v)) }
    static func newUInt32(_ v: UInt32) -> JustValue { JustCompat.constants.ctx.number(Int(v)) }
    static func newInt64(_ v: Int64) -> JustValue { JustCompat.constants.ctx.number(Int(v)) }
    /// Just keeps integral doubles as int32 (D6): `isInt` may be true for a value JeffJS would hold as a float64.
    static func newFloat64(_ v: Double) -> JustValue { JustCompat.constants.ctx.number(v) }
    static func newBool(_ v: Bool) -> JustValue { v ? JustCompat.constants.trueValue : JustCompat.constants.falseValue }

    var isUndefined: Bool { kind == .undefined }
    var isNull: Bool { kind == .null }
    var isNullOrUndefined: Bool { let k = kind; return k == .null || k == .undefined }
    var isException: Bool { kind == .exception }
    var isBool: Bool { kind == .bool }
    var isNumber: Bool { kind == .number }
    var isInt: Bool { asInt32 != nil }
    var isFloat64: Bool { kind == .number && asInt32 == nil }
    var isString: Bool { kind == .string }
    var isSymbol: Bool { kind == .symbol }
    var isBigInt: Bool { kind == .bigint }
    /// Callable object (JeffJS `isFunction`).
    var isFunction: Bool {
        guard isObject else { return false }
        return (JustCompat.current ?? JustCompat.constants.ctx).isCallable(self)
    }

    /// Tag reads with no JS (JeffJS's value-level conversions): 0 / false for other kinds. `toFloat64()` also reads
    /// int-held numbers (JeffJS returns 0 for an int there; Just stores integral doubles as ints).
    func toInt32() -> Int32 { asInt32 ?? (asBool.map { $0 ? 1 : 0 } ?? 0) }
    func toFloat64() -> Double { asDouble ?? 0 }
    func toNumber() -> Double { asDouble ?? .nan }
    func toBool() -> Bool { asBool ?? false }

    /// +1; returns `self` (JeffJS `dupValue`). Touches no heap state.
    @discardableResult
    func dupValue() -> JustValue { JustCompat.constants.ctx.retain(self) }

    /// -1, freed at zero, through the thread's current compat context (see the header).
    func freeValue() {
        guard JustCompat.isCell(self) else { return }
        guard let c = JustCompat.current else {
            assertionFailure("JustCompat: freeValue() of a heap value on a thread with no bound context (leaked)")
            return
        }
        c.release(self)
    }
}

// MARK: - Runtime (JeffJSRuntime names)

nonisolated extension JustRuntime {
    /// Microtask checkpoint; the number of jobs run.
    @discardableResult
    func executePendingJobs() -> Int { drainMicrotasks() }
    func isJobPending() -> Bool { hasPendingJobs }
    /// JeffJS `free()`: tear the runtime down (its contexts throw/trap afterwards).
    func free() { teardown() }
    /// JeffJS `setInterruptHandler`: `true` from the handler terminates the running script. `opaque` is ignored
    /// (capture state in the closure).
    func setInterruptHandler(_ handler: ((JustRuntime) -> Bool)?, opaque: Any? = nil) {
        guard let handler else { interruptHook = nil; return }
        interruptHook = { [unowned self] in handler(self) }
    }
}

// MARK: - Context (JeffJSContext names)

nonisolated extension JustContext {
    /// JeffJS `ctx.rt`.
    var rt: JustRuntime { owner }

    /// JeffJS `free()`: nothing to do; a context goes away with its last reference (its host functions then throw).
    func free() {}

    // Eval and exceptions

    /// `evalFlags`: JeffJS's JS_EVAL_* bits (TYPE_MODULE = 1, FLAG_STRICT = 8); everything else is a global script.
    func eval(input: String, filename: String, evalFlags: Int) -> JustValue {
        JustCompat.bind(self)
        let kind: JustContext.Kind = (evalFlags & 3) == 1 ? .module : ((evalFlags & 8) != 0 ? .strict : .global)
        return eval(source: input, filename: filename, kind: kind)
    }
    /// Owned; clears the pending exception (`.undefined` when none).
    func getException() -> JustValue { takeException() }

    // Values

    func getGlobalObject() -> JustValue { JustCompat.bind(self); return retain(global) }
    func newStringValue(_ s: String) -> JustValue { string(s) }
    func newObject() -> JustValue { makeObject() }
    func newPlainObject() -> JustValue { makeObject() }
    func newObjectProto(proto: JustValue) -> JustValue { makeObject(proto: proto) }
    func newArray() -> JustValue { makeArray() }

    /// JS ToString (runs `toString` / `Symbol.toPrimitive` on objects, as JeffJS's `toSwiftString`); nil if it threw
    /// (the exception stays pending) or for a symbol.
    func toSwiftString(_ v: JustValue) -> String? {
        guard v.isObject else { return string(of: v) }
        let ctor = get(global, "String")
        defer { release(ctor) }
        let s = call(ctor, this: .undefined, args: [v])
        if s.isException { return nil }
        defer { release(s) }
        return string(of: s)
    }
    /// JS ToNumber; nil if it threw.
    func toFloat64(_ v: JustValue) -> Double? { toDouble(v) }
    func isFunction(_ v: JustValue) -> Bool { isCallable(v) }
    /// `length` as an integer (0 when missing or not a number), as JeffJS.
    func getArrayLength(_ v: JustValue) -> Int64 { Int64(arrayLength(v) ?? 0) }

    // Properties (`value` consumed by the setters, as in JeffJS)

    func getPropertyStr(obj: JustValue, name: String) -> JustValue { get(obj, name) }
    func getPropertyUint32(obj: JustValue, index: UInt32) -> JustValue { get(obj, index: index) }
    /// false when the [[Set]] threw.
    @discardableResult
    func setPropertyStr(obj: JustValue, name: String, value: JustValue) -> Bool {
        set(obj, name, value)
        return !hasException
    }
    /// 0, or -1 when the [[Set]] threw.
    @discardableResult
    func setPropertyUint32(obj: JustValue, index: UInt32, value: JustValue) -> Int {
        set(obj, index: index, value)
        return hasException ? -1 : 0
    }
    /// `flags`: JeffJS JS_PROP_CONFIGURABLE (1) | WRITABLE (2) | ENUMERABLE (4), the same bits as JustPropertyAttributes.
    @discardableResult
    func definePropertyValue(_ obj: JustValue, name: String, value: JustValue, flags: Int) -> Int {
        define(obj, name, value, attributes: JustPropertyAttributes(rawValue: UInt8(flags & 7))) ? 0 : -1
    }
    func getPrototypeOf(_ v: JustValue) -> JustValue { getPrototype(v) }
    @discardableResult
    func setPrototypeOf(_ obj: JustValue, proto: JustValue) -> Bool { setPrototype(obj, proto) }

    // Calls (args borrowed, result owned)

    func callFunction(_ funcVal: JustValue, thisVal: JustValue, args: [JustValue]) -> JustValue {
        JustCompat.bind(self)
        return call(funcVal, this: thisVal, args: args)
    }
    func callConstructor(_ fn: JustValue, args: [JustValue]) -> JustValue {
        JustCompat.bind(self)
        return construct(fn, args: args)
    }

    // Throwing (return the result from a host function)

    func throwTypeError(message: String) -> JustValue { throwTypeError(message) }
    func throwRangeError(message: String) -> JustValue { throwRangeError(message) }
    func throwSyntaxError(message: String) -> JustValue { throwSyntaxError(message) }

    // Host functions

    /// A new function object (owned) running `function` with JeffJS's argument array.
    func newCFunction(_ function: @escaping JustCompatNativeFunc, name: String, length: Int) -> JustValue {
        makeFunction(name: name, length: length) { c, this, args in
            JustCompat.bind(c)
            return function(c, this, Array(args))
        }
    }
    /// A non-enumerable method `name` on `obj` (writable, configurable), as JeffJS.
    func setPropertyFunc(obj: JustValue, name: String, fn: @escaping JustCompatNativeFunc, length: Int) {
        defineFunction(on: obj, name: name, length: length) { c, this, args in
            JustCompat.bind(c)
            return fn(c, this, Array(args))
        }
    }
    func setGlobalFunc(name: String, fn: @escaping JustCompatNativeFunc, length: Int) {
        setPropertyFunc(obj: global, name: name, fn: fn, length: length)
    }

    // Realms

    /// A fresh realm on the same runtime (JeffJS returns nil on failure; Just does not fail). Just always installs the
    /// intrinsics.
    func newRealm(addIntrinsics: Bool) -> JustContext? { newRealm() }
}

// MARK: - Probe (the same source over both engines)

/// Runs the core subset through the `HydraJS*` names: it compiles against JeffJS in the default build and against Just
/// with HYDRADOM_ENGINE_JUST, which is what HOST-07 proves. Expected:
/// "5.0 | hifunction | throw TypeError: compat failure | 43.0 | 3 2.0 | 1 | [object Object]".
/// Makes its own runtime: call on a thread with no other runtime of the same engine entered.
nonisolated func rnJSCompatProbe() -> String {
    let rt = HydraJSRuntime()
    let ctx = rt.newContext()
    let global = ctx.getGlobalObject()
    var out: [String] = []
    func run(_ src: String) -> String {
        let v = ctx.eval(input: src, filename: "<compat>", evalFlags: JS_EVAL_TYPE_GLOBAL)
        if v.isException {
            let e = ctx.getException()
            defer { e.freeValue() }
            return "throw " + (ctx.toSwiftString(e) ?? "?")
        }
        defer { v.freeValue() }
        return ctx.toSwiftString(v) ?? "nil"
    }
    ctx.setPropertyFunc(obj: global, name: "hostAdd", fn: { c, _, args in
        let a = args.count > 0 ? (c.toFloat64(args[0]) ?? .nan) : .nan
        let b = args.count > 1 ? (c.toFloat64(args[1]) ?? .nan) : .nan
        return .newFloat64(a + b)
    }, length: 2)
    ctx.setPropertyFunc(obj: global, name: "hostFail", fn: { c, _, _ in
        c.throwTypeError(message: "compat failure")
    }, length: 0)
    let o = ctx.newObject()
    _ = ctx.setPropertyStr(obj: o, name: "greeting", value: ctx.newStringValue("hi"))
    _ = ctx.setPropertyStr(obj: global, name: "compatObj", value: o)   // consumes o

    let sum = ctx.eval(input: "hostAdd(2, 3)", filename: "<compat>", evalFlags: JS_EVAL_TYPE_GLOBAL)
    out.append(sum.isNumber ? String(ctx.toFloat64(sum) ?? -1) : "?")
    sum.freeValue()
    out.append(run("compatObj.greeting + typeof hostAdd"))
    out.append(run("hostFail()"))

    let f = ctx.eval(input: "(function (x, y) { return x * y + this.k; })", filename: "<compat>", evalFlags: JS_EVAL_TYPE_GLOBAL)
    let thisObj = ctx.newObject()
    _ = ctx.setPropertyStr(obj: thisObj, name: "k", value: .newInt32(1))
    let r = ctx.callFunction(f, thisVal: thisObj, args: [.newInt32(6), .newInt32(7)])
    out.append(r.isNumber ? String(ctx.toFloat64(r) ?? -1) : "?")
    r.freeValue(); thisObj.freeValue(); f.freeValue()

    let arr = ctx.eval(input: "[1, 2, 3]", filename: "<compat>", evalFlags: JS_EVAL_TYPE_GLOBAL)
    let e1 = ctx.getPropertyUint32(obj: arr, index: 1)
    out.append("\(ctx.getArrayLength(arr)) \(ctx.toFloat64(e1) ?? -1)")
    e1.freeValue(); arr.freeValue()

    _ = run("var compatLog = []; Promise.resolve(1).then(function (v) { compatLog.push(v); }); 0")
    _ = rt.executePendingJobs()
    out.append(run("compatLog.join()"))
    out.append(run("({})"))

    global.freeValue()
    ctx.free()
    rt.free()
    return out.joined(separator: " | ")
}
