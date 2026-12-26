// NavigationTiming.swift — Navigation Timing Level 2 (`PerformanceNavigationTiming`), the legacy `performance.timing` /
// `performance.navigation` (Navigation Timing Level 1), User Timing marks and measures and a `PerformanceObserver`,
// from the app's real load timeline. Both engines, main context and JeffJS frame realms. Navigation timing / keepalive
//
// Before: `performance.getEntriesByType('navigation')` was empty, `performance.timing` the Chrome stubs' four fields
// with a fractional `navigationStart`, `performance.navigation` a plain object (`[object Object]`), and JeffJS's time
// origin was the engine's creation, not the navigation's start — a search site's pings said `nt=null` / `trs=-1`.
//
// Native half: one `Timeline` per document. The host (phone `PageEngine.load`) creates it at the navigation's start —
// that instant is the document's **time origin** (HR-Time §5: `performance.timeOrigin`, and `performance.now()` counts
// from it) — and fills the fetch phases from the document request's `URLSessionTaskMetrics` (`noteDocumentMetrics`,
// recorded by `ResourceHTTPCache.load` for `.document` requests: redirects, DNS, connect, TLS, request, response,
// protocol, sizes) and the previous same-origin document's `unload` event; `ScriptEngine` marks the document phases
// (domInteractive, DOMContentLoaded, domComplete, load). A host that sets nothing (the watch, frame realms) gets a
// timeline starting at the engine's creation.
//
// JS half (`glue`, part of the `<poly:dynamic>` text — constant, no `.jfbc` regen): reads the timeline
// through `__rnNavTiming()` (taken into the closure and deleted) and defines the interfaces with
// WebKit's members as prototype accessors over private slots (no own properties on an instance; the
// Safari surface pass then orders them as WebKit's capture): PerformanceEntry → PerformanceResourceTiming
// → PerformanceNavigationTiming, PerformanceMark / PerformanceMeasure, PerformancePaintTiming,
// PerformanceTiming, PerformanceNavigation, PerformanceObserver(+EntryList); `performance.timing`,
// `.navigation`, `getEntries*`, `mark` / `measure` / `clear*`, `toJSON`. Entry values are whole
// milliseconds relative to the time origin; legacy values are integer epoch ms, 0 for a phase that
// did not happen. `HYDRADOM_NAV_TIMING=0` = the old stubs (A/B).

import Foundation
import Just
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

nonisolated enum NavigationTiming {

    static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_NAV_TIMING"] != "0"

    /// The phases, in the order of `__rnNavTiming()`'s relative values (after the 8 leading fields).
    enum Phase: Int, CaseIterable {
        case redirectStart, redirectEnd, fetchStart, domainLookupStart, domainLookupEnd, connectStart, connectEnd,
             secureConnectionStart, requestStart, responseStart, responseEnd, unloadEventStart, unloadEventEnd,
             domLoading, domInteractive, domContentLoadedEventStart, domContentLoadedEventEnd, domComplete,
             loadEventStart, loadEventEnd
    }

    private static let phasesByName = Dictionary(uniqueKeysWithValues: Phase.allCases.map { (String(describing: $0), $0) })

    /// Phases that must not run backwards (Navigation Timing L2 §4 processing model); a value earlier
    /// than the previous one (clock granularity between the metrics and our own marks) is raised to it.
    private static let monotonic: [Phase] = [.fetchStart, .domainLookupStart, .domainLookupEnd, .connectStart, .connectEnd,
                                             .requestStart, .responseStart, .responseEnd, .domLoading, .domInteractive,
                                             .domContentLoadedEventStart, .domContentLoadedEventEnd, .domComplete,
                                             .loadEventStart, .loadEventEnd]

    /// One document's load timeline (CFAbsoluteTime seconds; written on the main thread, read by the
    /// JS natives on the JS thread — the lock keeps both sides whole).
    final class Timeline: @unchecked Sendable {
        /// The navigation's start: the document's time origin.
        let start: CFAbsoluteTime
        private let lock = NSLock()
        private var marks: [Phase: CFAbsoluteTime] = [:]
        private var _type = "navigate"
        private var _name = ""
        private var _protocol = ""
        private var _redirectCount = 0
        private var _sizes = (transfer: 0, encoded: 0, decoded: 0)

        init(start: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) { self.start = start }

        /// HR-Time §5 `timeOrigin`: Unix-epoch milliseconds.
        var timeOriginEpochMs: Double { (start + kCFAbsoluteTimeIntervalSince1970) * 1000 }

        var type: String {
            get { lock.lock(); defer { lock.unlock() }; return _type }
            set { lock.lock(); _type = newValue; lock.unlock() }
        }
        var name: String {
            get { lock.lock(); defer { lock.unlock() }; return _name }
            set { lock.lock(); _name = newValue; lock.unlock() }
        }

        /// Sets a phase (overwrites).
        func set(_ phase: Phase, _ t: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
            lock.lock(); marks[phase] = t; lock.unlock()
        }

        /// Marks a phase the first time it happens.
        func mark(_ phase: Phase, _ t: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
            lock.lock(); if marks[phase] == nil { marks[phase] = t }; lock.unlock()
        }

        func value(_ phase: Phase) -> CFAbsoluteTime? {
            lock.lock(); defer { lock.unlock() }; return marks[phase]
        }

        func setNetwork(protocol p: String, redirectCount: Int, transfer: Int, encoded: Int, decoded: Int) {
            lock.lock()
            _protocol = p; _redirectCount = redirectCount; _sizes = (transfer, encoded, decoded)
            lock.unlock()
        }

        /// The fetch of a document that never went to the network (an `about:` / `srcdoc` document, the
        /// in-memory page cache): every fetch phase at `t`, no connection, nothing transferred.
        func setLocalFetch(at t: CFAbsoluteTime, bodyBytes: Int) {
            for p: Phase in [.fetchStart, .domainLookupStart, .domainLookupEnd, .connectStart, .connectEnd,
                             .requestStart, .responseStart, .responseEnd] { set(p, t) }
            setNetwork(protocol: "", redirectCount: 0, transfer: 0, encoded: bodyBytes, decoded: bodyBytes)
        }

        /// `__rnNavTiming()`: [timeOrigin (epoch ms), name, type, nextHopProtocol, redirectCount, transferSize,
        /// encodedBodySize, decodedBodySize, then one value per `Phase`: whole ms since the time origin, -1 =
        /// did not happen (yet)].
        func snapshot() -> [Any] {
            lock.lock()
            let m = marks, type = _type, name = _name, proto = _protocol, redirects = _redirectCount, sizes = _sizes
            lock.unlock()
            return [timeOriginEpochMs, name, type, proto, redirects, sizes.transfer, sizes.encoded, sizes.decoded]
                + relativeMilestones(m)
        }

        func justSnapshot() -> JustNavigationTimingSnapshot {
            lock.lock()
            let observed = marks, name = _name, type = _type, protocolName = _protocol
            let redirects = _redirectCount, sizes = _sizes
            lock.unlock()

            let offsets = relativeMilestones(observed)
            var milestones: [JustNavigationTimingPhase: Double] = [:]
            for phase in JustNavigationTimingPhase.allCases {
                guard let index = NavigationTiming.phasesByName[phase.rawValue]?.rawValue else { continue }
                let offset = offsets[index]
                if offset >= 0 { milestones[phase] = offset }
            }
            return JustNavigationTimingSnapshot(name: name, type: JustNavigationTimingType(rawValue: type) ?? .navigate,
                nextHopProtocol: protocolName, redirectCount: UInt16(clamping: redirects),
                transferSize: UInt64(clamping: sizes.transfer), encodedBodySize: UInt64(clamping: sizes.encoded),
                decodedBodySize: UInt64(clamping: sizes.decoded), milestones: milestones)
        }

        private func relativeMilestones(_ marks: [Phase: CFAbsoluteTime]) -> [Double] {
            var rel = [Double](repeating: -1, count: Phase.allCases.count)
            for (p, t) in marks { rel[p.rawValue] = max(0, ((t - start) * 1000).rounded(.down)) }
            var floor = 0.0
            for p in NavigationTiming.monotonic where rel[p.rawValue] >= 0 {
                if rel[p.rawValue] < floor { rel[p.rawValue] = floor }
                floor = rel[p.rawValue]
            }
            return rel
        }
    }

    // MARK: - The document request's metrics (ResourceHTTPCache.load, `.document` requests)

    private static let metricsLock = NSLock()
    nonisolated(unsafe) private static var documentMetrics: [String: URLSessionTaskMetrics] = [:]

    /// Called for every document request (the page's and frames'), keyed by the URL it was asked for.
    static func noteDocumentMetrics(_ metrics: URLSessionTaskMetrics, requestURL: URL?) {
        guard enabled, let key = requestURL?.absoluteString else { return }
        metricsLock.lock()
        if documentMetrics.count > 16 { documentMetrics.removeAll() }
        documentMetrics[key] = metrics
        metricsLock.unlock()
    }

    static func takeDocumentMetrics(for url: URL) -> URLSessionTaskMetrics? {
        metricsLock.lock(); defer { metricsLock.unlock() }
        return documentMetrics.removeValue(forKey: url.absoluteString)
    }

    /// The fetch phases of a document from its request's metrics (Navigation Timing L2 §4 / Resource
    /// Timing §4.6): redirects only when every hop stayed same-origin with the document; DNS / connect /
    /// TLS of the final request (a reused connection reports none → fetchStart); sizes of the final
    /// response (transferSize = headers + body as received, 0 from the cache).
    static func apply(_ metrics: URLSessionTaskMetrics, to t: Timeline, documentURL: URL, fallbackBodyBytes: Int) {
        let tx = metrics.transactionMetrics
        guard let last = tx.last else { return }
        func cf(_ d: Date?) -> CFAbsoluteTime? { d?.timeIntervalSinceReferenceDate }
        // Redirect hops are the earlier transactions answered with a 3xx (a cache lookup before the network
        // load is a transaction too, not a redirect).
        let hops = tx.dropLast().filter { m in
            guard let http = m.response as? HTTPURLResponse else { return false }
            return (300...399).contains(http.statusCode) && http.statusCode != 304
        }
        let sameOrigin = hops.allSatisfy { m in m.request.url.map { JeffJSRequestHeaders.sameOrigin($0, documentURL) } ?? false }
        let redirectCount = hops.isEmpty || !sameOrigin ? 0 : hops.count
        var redirectEnd: CFAbsoluteTime? = nil
        if redirectCount > 0, let rs = cf(hops.first?.fetchStartDate), let re = cf(hops.last?.responseEndDate) {
            t.set(.redirectStart, rs); t.set(.redirectEnd, re)
            redirectEnd = re
        }
        var fetchStart = cf(last.fetchStartDate) ?? t.value(.fetchStart) ?? CFAbsoluteTimeGetCurrent()
        if let redirectEnd, fetchStart < redirectEnd { fetchStart = redirectEnd }   // after the last redirect
        t.set(.fetchStart, fetchStart)
        let dnsStart = cf(last.domainLookupStartDate) ?? fetchStart
        let dnsEnd = cf(last.domainLookupEndDate) ?? dnsStart
        t.set(.domainLookupStart, dnsStart); t.set(.domainLookupEnd, dnsEnd)
        let connectStart = cf(last.connectStartDate) ?? dnsEnd
        let connectEnd = cf(last.connectEndDate) ?? connectStart
        t.set(.connectStart, connectStart); t.set(.connectEnd, connectEnd)
        if let ss = cf(last.secureConnectionStartDate), documentURL.scheme?.lowercased() == "https" { t.set(.secureConnectionStart, ss) }
        let requestStart = cf(last.requestStartDate) ?? connectEnd
        let responseStart = cf(last.responseStartDate) ?? requestStart
        t.set(.requestStart, requestStart); t.set(.responseStart, responseStart)
        t.set(.responseEnd, cf(last.responseEndDate) ?? responseStart)
        let fromCache = last.resourceFetchType == .localCache
        let encoded = Int(last.countOfResponseBodyBytesReceived)
        let decoded = Int(last.countOfResponseBodyBytesAfterDecoding)
        let transfer = fromCache ? 0 : Int(last.countOfResponseHeaderBytesReceived) + encoded
        t.setNetwork(protocol: last.networkProtocolName ?? (fromCache ? "" : "http/1.1"), redirectCount: redirectCount,
                     transfer: transfer, encoded: fromCache || encoded == 0 ? fallbackBodyBytes : encoded,
                     decoded: fromCache || decoded == 0 ? fallbackBodyBytes : decoded)
    }

    // MARK: - Natives

    /// JeffJS: `performance.now()` / `timeOrigin` on the navigation's time origin (natively, whole ms as
    /// before) and `__rnNavTiming` for the glue. After `JeffJSWebAPIsBridge.register` (it makes `performance`).

    // MARK: - JS half

    static var glue: String { enabled ? glueSource : "" }

    private static let glueSource = #"""
    (function () {
      var N = typeof window.__rnNavTiming === 'function' ? window.__rnNavTiming : null;
      try { delete window.__rnNavTiming; } catch (e) {}
      var P = window.performance;
      if (!N || !P || typeof P !== 'object') return;
      var D0 = N(), ORIGIN = D0[0], H = 8;
      // HR-Time §5: the time origin is the navigation's start (JeffJS installs native ones on it).
      if (Math.abs(Number(P.timeOrigin) - ORIGIN) > 1) {
        try { Object.defineProperty(P, 'timeOrigin', { value: ORIGIN, writable: true, configurable: true, enumerable: true }); } catch (e) { P.timeOrigin = ORIGIN; }
        var DN = Date.now;
        P.now = { now: function () { return Math.max(0, Math.floor(DN() - ORIGIN)); } }.now;
      }
      var PH = ['redirectStart', 'redirectEnd', 'fetchStart', 'domainLookupStart', 'domainLookupEnd', 'connectStart', 'connectEnd',
                'secureConnectionStart', 'requestStart', 'responseStart', 'responseEnd', 'unloadEventStart', 'unloadEventEnd',
                'domLoading', 'domInteractive', 'domContentLoadedEventStart', 'domContentLoadedEventEnd', 'domComplete',
                'loadEventStart', 'loadEventEnd'];
      var cache = null;
      function nav() {
        if (!cache) { cache = N(); try { Promise.resolve().then(function () { cache = null; }); } catch (e) { cache = null; } }
        return cache;
      }
      function rel(k) { var v = nav()[H + PH.indexOf(k)]; return v > 0 ? v : 0; }
      function happened(k) { return nav()[H + PH.indexOf(k)] >= 0; }
      var slots = new WeakMap();
      // JSC: `performance` is a plain object ([object Object]); WebKit's is a Performance (JeffJS: the surface
      // pass inserts its interface prototype).
      if (!window.__rnEngineJeffJS && Object.getPrototypeOf(P) === Object.prototype) {
        try {
          var PerfI = typeof window.Performance === 'function' ? window.Performance : null;
          if (!PerfI) {
            PerfI = { Performance: function () { throw new TypeError('Illegal constructor'); } }.Performance;
            PerfI.prototype = Object.create(typeof EventTarget === 'function' && EventTarget.prototype ? EventTarget.prototype : Object.prototype);
            Object.defineProperty(PerfI.prototype, 'constructor', { value: PerfI, writable: true, configurable: true });
            Object.defineProperty(PerfI.prototype, Symbol.toStringTag, { value: 'Performance', configurable: true });
            Object.defineProperty(window, 'Performance', { value: PerfI, writable: true, configurable: true, enumerable: false });
          }
          if (PerfI.prototype && PerfI.prototype !== Object.prototype) Object.setPrototypeOf(P, PerfI.prototype);
        } catch (e) {}
      }
      function def(o, k, v) { Object.defineProperty(o, k, { value: v, writable: true, configurable: true, enumerable: false }); }
      function iface(name, parent, len, ctor) {
        var F = ctor || { [name]: function () { throw new TypeError('Illegal constructor'); } }[name];
        Object.defineProperty(F, 'length', { value: len || 0, configurable: true });
        var proto = Object.create(parent ? parent.prototype : Object.prototype);
        def(proto, 'constructor', F);
        Object.defineProperty(F, 'prototype', { value: proto, writable: false, enumerable: false, configurable: false });
        if (parent) Object.setPrototypeOf(F, parent);
        try { Object.defineProperty(proto, Symbol.toStringTag, { value: name, configurable: true }); } catch (e) {}
        def(window, name, F);
        return F;
      }
      // A WebIDL attribute: a getter on the prototype, brand-checked against the private slot.
      function attr(F, iname, key, get) {
        var o = { get [key]() {
          var s = slots.get(this);
          if (!s || !s.is[iname]) throw new TypeError('The ' + iname + '.' + key + ' getter can only be used on instances of ' + iname);
          return get(s);
        } };
        var g = Object.getOwnPropertyDescriptor(o, key).get;
        Object.defineProperty(F.prototype, key, { get: g, configurable: true, enumerable: true });
      }
      function op(F, iname, key, len, fn) {
        var f = { [key]: function () {
          var s = slots.get(this);
          if (!s || !s.is[iname]) throw new TypeError('Can only call ' + iname + '.' + key + ' on instances of ' + iname);
          return fn.apply(this, [s].concat(Array.prototype.slice.call(arguments)));
        } }[key];
        Object.defineProperty(f, 'length', { value: len, configurable: true });
        def(F.prototype, key, f);
      }
      function make(F, s, kinds) { var o = Object.create(F.prototype); s.is = {}; kinds.forEach(function (k) { s.is[k] = true; }); slots.set(o, s); return o; }

      // ---- PerformanceEntry and its subclasses (Performance Timeline §5, Resource Timing §4, NT L2 §5) ----
      var PE = iface('PerformanceEntry', null, 0);
      ['name', 'entryType', 'startTime', 'duration'].forEach(function (k) { attr(PE, 'PerformanceEntry', k, function (s) { return s.get(k); }); });
      op(PE, 'PerformanceEntry', 'toJSON', 0, function (s) { return s.json(); });
      var PRT = iface('PerformanceResourceTiming', PE, 0);
      var RK = ['initiatorType', 'nextHopProtocol', 'workerStart', 'redirectStart', 'redirectEnd', 'fetchStart', 'domainLookupStart',
                'domainLookupEnd', 'connectStart', 'connectEnd', 'secureConnectionStart', 'requestStart', 'responseStart',
                'responseEnd', 'transferSize', 'encodedBodySize', 'decodedBodySize', 'serverTiming'];
      RK.forEach(function (k) { attr(PRT, 'PerformanceResourceTiming', k, function (s) { return s.get(k); }); });
      op(PRT, 'PerformanceResourceTiming', 'toJSON', 0, function (s) { return s.json(); });
      var PNT = iface('PerformanceNavigationTiming', PRT, 0);
      var NK = ['unloadEventStart', 'unloadEventEnd', 'domInteractive', 'domContentLoadedEventStart', 'domContentLoadedEventEnd',
                'domComplete', 'loadEventStart', 'loadEventEnd', 'type', 'redirectCount'];
      NK.forEach(function (k) { attr(PNT, 'PerformanceNavigationTiming', k, function (s) { return s.get(k); }); });
      op(PNT, 'PerformanceNavigationTiming', 'toJSON', 0, function (s) { return s.json(); });
      var PMark = iface('PerformanceMark', PE, 1, { PerformanceMark: function PerformanceMark(markName, markOptions) {
        if (!new.target) throw new TypeError("Constructor requires 'new' operator");
        if (arguments.length < 1) throw new TypeError('Not enough arguments');
        var r = markRecord(markName, markOptions);
        var o = Object.create(new.target.prototype);
        r.is = { PerformanceEntry: true, PerformanceMark: true };
        slots.set(o, r);
        return o;
      } }.PerformanceMark);
      attr(PMark, 'PerformanceMark', 'detail', function (s) { return s.detail; });
      var PMeasure = iface('PerformanceMeasure', PE, 0);
      attr(PMeasure, 'PerformanceMeasure', 'detail', function (s) { return s.detail; });
      iface('PerformancePaintTiming', PE, 0);

      var ENTRY_KEYS = ['name', 'entryType', 'startTime', 'duration'];
      var NAV_KEYS = ENTRY_KEYS.concat(RK, NK);
      function navValue(k) {
        var d = nav();
        switch (k) {
          case 'name': return d[1];
          case 'entryType': return 'navigation';
          case 'startTime': return 0;
          case 'duration': return rel('loadEventEnd');
          case 'initiatorType': return 'navigation';
          case 'nextHopProtocol': return d[3];
          case 'workerStart': return 0;
          case 'transferSize': return d[5];
          case 'encodedBodySize': return d[6];
          case 'decodedBodySize': return d[7];
          case 'serverTiming': return [];
          case 'type': return d[2];
          case 'redirectCount': return d[4];
          default: return rel(k);
        }
      }
      var navRecord = { get: navValue, json: function () { var j = {}; NAV_KEYS.forEach(function (k) { j[k] = navValue(k); }); return j; } };
      var NAV = make(PNT, navRecord, ['PerformanceEntry', 'PerformanceResourceTiming', 'PerformanceNavigationTiming']);

      // ---- performance.timing / performance.navigation (Navigation Timing L1, legacy) ----
      var TK = ['navigationStart', 'unloadEventStart', 'unloadEventEnd', 'redirectStart', 'redirectEnd', 'fetchStart', 'domainLookupStart',
                'domainLookupEnd', 'connectStart', 'connectEnd', 'secureConnectionStart', 'requestStart', 'responseStart', 'responseEnd',
                'domLoading', 'domInteractive', 'domContentLoadedEventStart', 'domContentLoadedEventEnd', 'domComplete',
                'loadEventStart', 'loadEventEnd'];
      function legacy(k) {
        if (k === 'navigationStart') return Math.floor(ORIGIN);
        return happened(k) ? Math.floor(ORIGIN + rel(k)) : 0;
      }
      var PT = iface('PerformanceTiming', null, 0);
      TK.forEach(function (k) { attr(PT, 'PerformanceTiming', k, function () { return legacy(k); }); });
      op(PT, 'PerformanceTiming', 'toJSON', 0, function () { var j = {}; TK.forEach(function (k) { j[k] = legacy(k); }); return j; });
      var TIMING = make(PT, {}, ['PerformanceTiming']);
      var PN = iface('PerformanceNavigation', null, 0);
      var NC = { TYPE_NAVIGATE: 0, TYPE_RELOAD: 1, TYPE_BACK_FORWARD: 2, TYPE_RESERVED: 255 };
      function navType() { var t = nav()[2]; return t === 'reload' ? 1 : t === 'back_forward' ? 2 : 0; }
      attr(PN, 'PerformanceNavigation', 'type', navType);
      attr(PN, 'PerformanceNavigation', 'redirectCount', function () { return nav()[4]; });
      op(PN, 'PerformanceNavigation', 'toJSON', 0, function () { return { type: navType(), redirectCount: nav()[4] }; });
      Object.keys(NC).forEach(function (k) {
        Object.defineProperty(PN, k, { value: NC[k], enumerable: true });
        Object.defineProperty(PN.prototype, k, { value: NC[k], enumerable: true });
      });
      var NAVIGATION = make(PN, {}, ['PerformanceNavigation']);

      // ---- User Timing L3 (marks / measures) ----
      var marks = [], measures = [];
      function now() { return P.now(); }
      function syntaxError(msg) { try { return new DOMException(msg, 'SyntaxError'); } catch (e) { return new SyntaxError(msg); } }
      function clone(v) { try { return typeof structuredClone === 'function' ? structuredClone(v) : v; } catch (e) { throw e; } }
      function entryRecord(name, type, start, duration, detail) {
        var r = { name: name, entryType: type, startTime: start, duration: duration, detail: detail };
        r.get = function (k) { return r[k]; };
        r.json = function () { return { name: r.name, entryType: r.entryType, startTime: r.startTime, duration: r.duration, detail: r.detail }; };
        return r;
      }
      function markRecord(markName, markOptions) {
        var name = String(markName);
        if (TK.indexOf(name) >= 0) throw syntaxError("'" + name + "' is part of the PerformanceTiming interface, and cannot be used as a mark name.");
        var o = markOptions == null ? {} : markOptions;
        var start = o.startTime !== undefined ? Number(o.startTime) : now();
        if (start < 0) throw new TypeError("'startTime' cannot be negative");
        return entryRecord(name, 'mark', start, 0, o.detail === undefined ? null : clone(o.detail));
      }
      function markTime(v, what) {
        if (typeof v === 'number') { if (v < 0) throw new TypeError("'" + what + "' cannot be negative"); return v; }
        var name = String(v);
        if (TK.indexOf(name) >= 0) {
          var t = legacy(name);
          if (!t) { try { throw new DOMException("'" + name + "' is empty: either the event hasn't happened yet, or it would provide cross-origin timing information.", 'InvalidAccessError'); } catch (e) { throw e; } }
          return t - Math.floor(ORIGIN);
        }
        for (var i = marks.length - 1; i >= 0; i--) if (slots.get(marks[i]).name === name) return slots.get(marks[i]).startTime;
        throw syntaxError("No mark named '" + name + "' exists");
      }
      def(P, 'mark', { mark: function (markName, markOptions) {
        if (arguments.length < 1) throw new TypeError('Not enough arguments');
        var r = markRecord(markName, markOptions);
        var m = make(PMark, r, ['PerformanceEntry', 'PerformanceMark']);
        marks.push(m); queue(m);
        return m;
      } }.mark);
      Object.defineProperty(P.mark, 'length', { value: 1, configurable: true });
      def(P, 'measure', { measure: function (measureName, startOrOptions, endMark) {
        if (arguments.length < 1) throw new TypeError('Not enough arguments');
        var name = String(measureName), o = null;
        if (startOrOptions !== null && typeof startOrOptions === 'object') {
          o = startOrOptions;
          var has = function (k) { return o[k] !== undefined; };
          if (endMark !== undefined) throw new TypeError("If a non-empty PerformanceMeasureOptions object was passed, |endMark| must not be passed.");
          if ((has('start') || has('end') || has('duration') || has('detail')) && !has('start') && !has('end')) throw new TypeError("If a non-empty PerformanceMeasureOptions object was passed, at least one of its 'start' or 'end' members must be present.");
          if (has('start') && has('end') && has('duration')) throw new TypeError("If a non-empty PerformanceMeasureOptions object was passed, it must not have all of its 'start', 'duration', and 'end' members present.");
        }
        var end, start;
        if (endMark !== undefined) end = markTime(endMark, 'end');
        else if (o && o.end !== undefined) end = markTime(o.end, 'end');
        else if (o && o.start !== undefined && o.duration !== undefined) end = markTime(o.start, 'start') + Number(o.duration);
        else end = now();
        if (o && o.start !== undefined) start = markTime(o.start, 'start');
        else if (o && o.duration !== undefined && o.end !== undefined) start = end - Number(o.duration);
        else if (!o && startOrOptions !== undefined) start = markTime(startOrOptions, 'start');
        else start = 0;
        var r = entryRecord(name, 'measure', start, end - start, o && o.detail !== undefined ? clone(o.detail) : null);
        var m = make(PMeasure, r, ['PerformanceEntry', 'PerformanceMeasure']);
        measures.push(m); queue(m);
        return m;
      } }.measure);
      Object.defineProperty(P.measure, 'length', { value: 1, configurable: true });
      function clearer(list) { return function (name) {
        if (name === undefined) { list.length = 0; return; }
        var n = String(name);
        for (var i = list.length - 1; i >= 0; i--) if (slots.get(list[i]).name === n) list.splice(i, 1);
      }; }
      def(P, 'clearMarks', { clearMarks: function (n) { clearer(marks)(n); } }.clearMarks);
      def(P, 'clearMeasures', { clearMeasures: function (n) { clearer(measures)(n); } }.clearMeasures);

      // ---- Performance Timeline §3 (getEntries*) ----
      function entryOf(e) { return slots.get(e); }
      function all() {
        var l = [NAV].concat(marks, measures);
        return l.map(function (e, i) { return [e, i]; }).sort(function (a, b) {
          return (entryOf(a[0]).get('startTime') - entryOf(b[0]).get('startTime')) || (a[1] - b[1]);
        }).map(function (x) { return x[0]; });
      }
      function byType(t) { return t === 'navigation' ? [NAV] : t === 'mark' ? marks.slice() : t === 'measure' ? measures.slice() : []; }
      def(P, 'getEntries', { getEntries: function () { return all(); } }.getEntries);
      def(P, 'getEntriesByType', { getEntriesByType: function (type) {
        if (arguments.length < 1) throw new TypeError('Not enough arguments');
        return byType(String(type));
      } }.getEntriesByType);
      def(P, 'getEntriesByName', { getEntriesByName: function (name, type) {
        if (arguments.length < 1) throw new TypeError('Not enough arguments');
        var n = String(name), l = type === undefined ? all() : byType(String(type));
        return l.filter(function (e) { return entryOf(e).get('name') === n; });
      } }.getEntriesByName);
      def(P, 'timing', TIMING);
      def(P, 'navigation', NAVIGATION);
      def(P, 'toJSON', { toJSON: function () { return { timeOrigin: P.timeOrigin, timing: TIMING.toJSON(), navigation: NAVIGATION.toJSON() }; } }.toJSON);

      // ---- PerformanceObserver (Performance Timeline §6) ----
      var SUPPORTED = ['event', 'first-input', 'largest-contentful-paint', 'mark', 'measure', 'navigation', 'paint', 'resource'];
      var observers = [];
      var PO = iface('PerformanceObserver', null, 1, { PerformanceObserver: function PerformanceObserver(callback) {
        if (!new.target) throw new TypeError("Constructor requires 'new' operator");
        if (typeof callback !== 'function') throw new TypeError("Argument 1 ('callback') to the PerformanceObserver constructor must be a function");
        var o = Object.create(new.target.prototype);
        slots.set(o, { is: { PerformanceObserver: true }, cb: callback, types: [], buffer: [], seen: [], scheduled: false });
        return o;
      } }.PerformanceObserver);
      def(PO, 'supportedEntryTypes', Object.freeze(SUPPORTED.slice()));
      var POEL = iface('PerformanceObserverEntryList', null, 0);
      function list(entries) { var l = make(POEL, { entries: entries }, ['PerformanceObserverEntryList']); return l; }
      op(POEL, 'PerformanceObserverEntryList', 'getEntries', 0, function (s) { return s.entries.slice(); });
      op(POEL, 'PerformanceObserverEntryList', 'getEntriesByType', 1, function (s, t) { return s.entries.filter(function (e) { return entryOf(e).get('entryType') === String(t); }); });
      op(POEL, 'PerformanceObserverEntryList', 'getEntriesByName', 1, function (s, n, t) {
        return s.entries.filter(function (e) { var r = entryOf(e); return r.get('name') === String(n) && (t === undefined || r.get('entryType') === String(t)); });
      });
      function deliver(obs) {
        var s = slots.get(obs);
        s.scheduled = false;
        if (!s.buffer.length || observers.indexOf(obs) < 0) return;
        var entries = s.buffer; s.buffer = [];
        try { s.cb.call(obs, list(entries), obs); } catch (e) { setTimeout(function () { throw e; }, 0); }
      }
      function push(obs, e) {
        var s = slots.get(obs);
        if (s.seen.indexOf(e) >= 0) return;
        s.seen.push(e); s.buffer.push(e);
        if (!s.scheduled) { s.scheduled = true; setTimeout(function () { deliver(obs); }, 0); }
      }
      function queue(e) {
        var t = entryOf(e).get('entryType');
        observers.forEach(function (obs) { if (slots.get(obs).types.indexOf(t) >= 0) push(obs, e); });
      }
      op(PO, 'PerformanceObserver', 'observe', 0, function (s, options) {
        var o = options || {};
        var types;
        if (o.entryTypes !== undefined) {
          if (o.type !== undefined) throw new TypeError("either 'entryTypes' or 'type' must be provided");
          types = Array.prototype.slice.call(o.entryTypes).map(String).filter(function (t) { return SUPPORTED.indexOf(t) >= 0; });
          if (!types.length) return;
          s.types = types;
        } else if (o.type !== undefined) {
          var t = String(o.type);
          if (SUPPORTED.indexOf(t) < 0) return;
          if (s.types.indexOf(t) < 0) s.types.push(t);
          types = [t];
        } else {
          throw new TypeError("no type or entryTypes were provided");
        }
        if (observers.indexOf(this) < 0) observers.push(this);
        if (o.buffered && o.type !== undefined) { var self = this; byType(types[0]).forEach(function (e) { push(self, e); }); }
      });
      op(PO, 'PerformanceObserver', 'disconnect', 0, function (s) {
        var i = observers.indexOf(this); if (i >= 0) observers.splice(i, 1);
        s.buffer = []; s.types = [];
      });
      op(PO, 'PerformanceObserver', 'takeRecords', 0, function (s) { var b = s.buffer; s.buffer = []; return b; });
      // The navigation entry is queued once the document has loaded (NT L2 §4: "queue the navigation timing entry").
      try { window.addEventListener('load', function () { setTimeout(function () { queue(NAV); }, 0); }); } catch (e) {}
    })();
    """#
}

