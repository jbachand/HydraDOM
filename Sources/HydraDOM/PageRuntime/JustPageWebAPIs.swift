// JustPageWebAPIs.swift
// Web APIs Safari has and Just lacked (a browser app API-parity pass). A sweep of Just's globals against the browser
// app's WKWebView capture (renderengine/JS/SafariSurface.swift) left ~390 window / navigator names missing. This file
// adds the ones a page can really use, each working, never a shape-only stub (the browser app's JeffJS polyfills had
// several of these as stubs or same-document versions; they are completed here):
//   - navigator.userActivation (UserActivation: sticky + transient activation from trusted input, 5 s as WebKit);
//   - navigator.clipboard (Clipboard, ClipboardItem): writeText / write of text go to the system pasteboard when the
//     page has transient activation (the browser app: an in-page string); readText / read reject NotAllowedError, as
//     Safari does
//     when the Paste callout is dismissed (this host shows no callout);
//   - navigator.locks (LockManager, Lock): Web Locks for the page (exclusive / shared, ifAvailable, steal, signal, query);
//   - navigator.getGamepads (no controller ever connects: []), navigator.mediaCapabilities (decodingInfo from the media
//     element's canPlayType; encodingInfo false: no encoder runs here);
//   - navigator.wakeLock (WakeLock, WakeLockSentinel): the screen idle timer is off while a sentinel is held; released
//     when the page is hidden, on pagehide and when the page host closes;
//   - screen.orientation (ScreenOrientation, change on an aspect flip, lock() NotSupportedError) and window.orientation;
//   - cookieStore (CookieStore, CookieChangeEvent) over document.cookie (the browser app ScriptEngine CookieStore,
//   change events)
//   - trustedTypes (TrustedTypePolicyFactory, TrustedTypePolicy, TrustedHTML / Script / ScriptURL with brands,
//     getAttributeType / getPropertyType; no CSP enforcement, sinks stringify) (the browser app: plain-string stub)
//   - DOMQuad, DataTransfer / DataTransferItem / DataTransferItemList / FileList (a constructed data store),
//     styleMedia, WebKitPoint + webkitConvertPointFromNodeToPage / FromPageToNode, performance.navigation;
//   - Event interfaces (CommandEvent, ContentVisibilityAutoStateChangeEvent, PageRevealEvent, PageSwapEvent,
//     AnimationPlaybackEvent, WebGLContextEvent, MediaEncryptedEvent, BlobEvent) with prototype getters;
//   - Element ARIA reflection (aria* strings, aria*Element(s) by id or explicitly set) and role; getHTML,
//     setHTMLUnsafe, outerText, enterKeyHint / inputMode / autocapitalize / autocorrect / autofocus, onfocusin /
//     onfocusout / onbeforeload;
//   - pointer capture (setPointerCapture / releasePointerCapture / hasPointerCapture, got / lostpointercapture, the
//     pointer's events retargeted to the capturing element, implicit release after pointerup / pointercancel);
//   - navigator.geolocation (Geolocation, GeolocationPositionError): the browser app ScriptEngine's, the app asks for
//   no location
//     permission, so requests end in PERMISSION_DENIED from a task, as Safari's after the user denies;
//   - speechSynthesis (SpeechSynthesis, SpeechSynthesisUtterance, SpeechSynthesisVoice, SpeechSynthesisEvent,
//     SpeechSynthesisErrorEvent) over AVSpeechSynthesizer (`JustPageSpeech`): the device's voices (WebKit's list:
//     every voice local), the page's queue, start / boundary / pause / resume / end events from the synthesizer,
//     cancel = interrupted / canceled errors; a page's speech stops when it closes (the browser app: shape-only stub)
//   - navigator.share / canShare: the system share sheet (UIActivityViewController) for title / text / url, with
//     transient activation, resolved when the sheet completes, AbortError when dismissed; data with files cannot be
//     shared from this host (canShare false, share NotAllowedError);
//   - createImageBitmap / ImageBitmap over a detached canvas (image, canvas, video, ImageBitmap, ImageData and Blob
//     sources, a source rectangle, resizeWidth / resizeHeight, imageOrientation flipY); drawImage, createPattern and
//     WebGL texImage2D / texSubImage2D take a bitmap (the browser app: a stub resolving {width: 0, height: 0}). Blob
//     sources go in as
//     data: URLs because the image loader here does not read blob: URLs.
// Every block checks first, so it turns itself off when Just grows the native member. Installed once per page realm
// before any page script (JustPageHost.boot, after JustPageCompat). Switches: `HYDRADOM_JUST_WEB_APIS_LEGACY=1` = nothing
// installed (the old behaviour); `HYDRADOM_JUST_WEB_APIS_SKIP=locks,clipboard,...` leaves blocks out (userActivation,
// clipboard, locks, gamepads, mediaCapabilities, wakeLock, orientation, cookieStore, trustedTypes, domQuad,
// dataTransfer, styleMedia, webkitPoint, perfNavigation, events, aria, htmlMembers, pointerCapture, geolocation,
// speech, share, imageBitmap);
// `HYDRADOM_JUST_WEB_APIS_DEBUG=1` prints `[JustWebAPIs] installed: ...` and each native clipboard / wake-lock call.

import Foundation
import Just
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif
#if canImport(AVFoundation) && !os(watchOS)
import AVFoundation
#endif

nonisolated enum JustPageWebAPIs {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_WEB_APIS_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_WEB_APIS_DEBUG"] == "1"
    static let skip: String = {
        let raw = ProcessInfo.processInfo.environment["HYDRADOM_JUST_WEB_APIS_SKIP"] ?? ""
        let names = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0.allSatisfy { $0.isLetter } }
        return "[" + names.map { "'\($0)'" }.joined(separator: ",") + "]"
    }()

    /// `(native, skipList) -> "names added"`; `native` has clipboardWrite(text) -> Bool and wakeLock(on) -> Bool.
    static let source = #"""
(function(native, skipList) {
  'use strict';
  var g = globalThis, added = [];
  function on(block) { return skipList.indexOf(block) < 0; }
  function has(name) { try { return typeof g[name] !== 'undefined'; } catch (e) { return true; } }
  function def(o, k, v) { try { Object.defineProperty(o, k, { value: v, writable: true, enumerable: false, configurable: true }); return true; } catch (e) { return false; } }
  function method(o, k, f) { try { Object.defineProperty(o, k, { value: f, writable: true, enumerable: true, configurable: true }); } catch (e) {} }
  function accessor(o, k, get, set) { try { Object.defineProperty(o, k, { get: get, set: set, enumerable: true, configurable: true }); } catch (e) {} }
  function tagged(proto, name) { try { Object.defineProperty(proto, Symbol.toStringTag, { value: name, configurable: true }); } catch (e) {} }
  function domErr(message, name) { return new DOMException(message, name); }
  function illegal(name) {
    var C = function() { throw new TypeError('Illegal constructor'); };
    def(C, 'name', name);
    tagged(C.prototype, name);
    return C;
  }
  // An interface whose instances the glue makes: `new` throws, `make()` returns an instance.
  function iface(name, parent) {
    var C = illegal(name);
    if (parent) { Object.setPrototypeOf(C.prototype, parent.prototype); Object.setPrototypeOf(C, parent); }
    C.make = function() { return Object.create(C.prototype); };
    return C;
  }
  function expose(name, C) { if (!has(name)) { def(g, name, C); added.push(name); } }
  function brand(map, o, what) { var s = map.get(o); if (!s) throw new TypeError('The ' + what + ' getter can only be used on instances of ' + what.split('.')[0]); return s; }
  function now() { try { return performance.now(); } catch (e) { return Date.now(); } }
  var NP = g.Navigator && g.Navigator.prototype;
  var notAllowed = 'The request is not allowed by the user agent or the platform in the current context, possibly because the user denied permission.';

  // ---- User activation (HTML §6.4.3): sticky + transient (WebKit: 5 s), from trusted input events. ----
  var activation = { last: -Infinity, ever: false };
  function transientActive() { return now() - activation.last < 5000; }
  if (on('userActivation') && NP && !('userActivation' in NP)) {
    var activate = function(e) {
      if (!e.isTrusted) return;
      if (e.type === 'keydown' && (e.key === 'Escape' || e.key === 'Shift' || e.key === 'Control' || e.key === 'Alt' || e.key === 'Meta')) return;
      if (e.type === 'pointerdown' && e.pointerType !== 'mouse') return;
      if (e.type === 'pointerup' && e.pointerType === 'mouse') return;
      activation.last = now(); activation.ever = true;
    };
    ['keydown', 'mousedown', 'pointerdown', 'pointerup', 'touchend'].forEach(function(t) { g.addEventListener(t, activate, true); });
    var UA = iface('UserActivation');
    accessor(UA.prototype, 'hasBeenActive', function() { return activation.ever; });
    accessor(UA.prototype, 'isActive', function() { return transientActive(); });
    var ua = UA.make();
    expose('UserActivation', UA);
    accessor(NP, 'userActivation', function() { return ua; });
    added.push('navigator.userActivation');
  }

  // ---- Async Clipboard (Clipboard API): write needs transient activation; reads ask the user in Safari
  // (the Paste callout), which this host does not show, so they end as a denied request. ----
  if (on('clipboard') && NP && !('clipboard' in NP) && typeof g.EventTarget === 'function' && native && native.clipboardWrite) {
    var itemData = new WeakMap();
    var ClipboardItem = function ClipboardItem(items, options) {
      if (!(this instanceof ClipboardItem)) throw new TypeError("Constructor requires 'new' operator");
      if (items === null || typeof items !== 'object') throw new TypeError("Argument 1 ('items') to the ClipboardItem constructor must be an object");
      var types = Object.keys(items);
      if (types.length === 0) throw new TypeError('At least one type must be specified');
      var map = {};
      types.forEach(function(t) { map[t] = items[t]; });
      var style = options && options.presentationStyle !== undefined ? String(options.presentationStyle) : 'unspecified';
      if (['unspecified', 'inline', 'attachment'].indexOf(style) < 0) throw new TypeError('Type error');
      itemData.set(this, { map: map, types: Object.freeze(types.slice()), style: style });
    };
    accessor(ClipboardItem.prototype, 'types', function() { return brand(itemData, this, 'ClipboardItem.types').types; });
    accessor(ClipboardItem.prototype, 'presentationStyle', function() { return brand(itemData, this, 'ClipboardItem.presentationStyle').style; });
    method(ClipboardItem.prototype, 'getType', function getType(type) {
      var d = itemData.get(this);
      if (!d) return Promise.reject(new TypeError("Can only call ClipboardItem.getType on instances of ClipboardItem"));
      type = String(type);
      if (!(type in d.map)) return Promise.reject(domErr('Unable to find a type matching ' + type + '.', 'NotFoundError'));
      return Promise.resolve(d.map[type]).then(function(v) { return v instanceof Blob ? v : new Blob([String(v)], { type: type }); });
    });
    def(ClipboardItem, 'supports', function supports(type) { return ['text/plain', 'text/html', 'text/uri-list', 'image/png'].indexOf(String(type)) >= 0; });
    tagged(ClipboardItem.prototype, 'ClipboardItem');
    var Clipboard = iface('Clipboard', g.EventTarget);
    var cb = new g.EventTarget();
    Object.setPrototypeOf(cb, Clipboard.prototype);
    method(Clipboard.prototype, 'readText', function readText() { return Promise.reject(domErr(notAllowed, 'NotAllowedError')); });
    method(Clipboard.prototype, 'read', function read() { return Promise.reject(domErr(notAllowed, 'NotAllowedError')); });
    method(Clipboard.prototype, 'writeText', function writeText(data) {
      if (arguments.length < 1) return Promise.reject(new TypeError('Not enough arguments'));
      var text = String(data);
      if (!transientActive()) return Promise.reject(domErr(notAllowed, 'NotAllowedError'));
      return native.clipboardWrite(text) ? Promise.resolve() : Promise.reject(domErr(notAllowed, 'NotAllowedError'));
    });
    method(Clipboard.prototype, 'write', function write(items) {
      if (!transientActive()) return Promise.reject(domErr(notAllowed, 'NotAllowedError'));
      var list = Array.prototype.slice.call(items || []);
      var item = list[0];
      if (!item || !itemData.get(item)) return Promise.reject(new TypeError("Argument 1 ('data') to Clipboard.write must be a sequence of ClipboardItem"));
      var types = itemData.get(item).types;
      var t = types.indexOf('text/plain') >= 0 ? 'text/plain' : types.indexOf('text/uri-list') >= 0 ? 'text/uri-list' : null;
      // Only text reaches the system pasteboard from this host.
      if (!t) return Promise.reject(domErr(notAllowed, 'NotAllowedError'));
      return item.getType(t).then(function(b) { return b.text(); }).then(function(s) {
        if (!native.clipboardWrite(s)) throw domErr(notAllowed, 'NotAllowedError');
      });
    });
    expose('Clipboard', Clipboard);
    expose('ClipboardItem', ClipboardItem);
    accessor(NP, 'clipboard', function() { return cb; });
    added.push('navigator.clipboard');
  }

  // ---- Web Locks (one page's lock manager: requests are granted in order, shared / exclusive, ifAvailable,
  // steal, signal). ----
  if (on('locks') && NP && !('locks' in NP)) {
    var lockState = new WeakMap();
    var Lock = iface('Lock');
    accessor(Lock.prototype, 'name', function() { return brand(lockState, this, 'Lock.name').name; });
    accessor(Lock.prototype, 'mode', function() { return brand(lockState, this, 'Lock.mode').mode; });
    var LockManager = iface('LockManager');
    var held = [], queue = [], clientId = (typeof crypto !== 'undefined' && crypto.randomUUID) ? crypto.randomUUID() : String(Math.random());
    function grantable(req) {
      for (var i = 0; i < held.length; i++) {
        var h = held[i];
        if (h.name === req.name && (h.mode === 'exclusive' || req.mode === 'exclusive')) return false;
      }
      for (var j = 0; j < queue.length && queue[j] !== req; j++) if (queue[j].name === req.name) return false;
      return true;
    }
    function release(h) {
      var i = held.indexOf(h);
      if (i >= 0) held.splice(i, 1);
      pump();
    }
    function grant(req) {
      var lock = Lock.make();
      lockState.set(lock, { name: req.name, mode: req.mode });
      var h = { name: req.name, mode: req.mode, lock: lock };
      held.push(h);
      req.holder = h;
      var p;
      try { p = Promise.resolve(req.callback(lock)); } catch (e) { p = Promise.reject(e); }
      req.waiting = p.then(function(v) { release(h); req.resolve(v); }, function(e) { release(h); req.reject(e); });
    }
    function pump() {
      for (var i = 0; i < queue.length;) {
        var r = queue[i];
        if (grantable(r)) { queue.splice(i, 1); grant(r); } else i++;
      }
    }
    var lm = LockManager.make();
    method(LockManager.prototype, 'request', function request(name, options, callback) {
      if (typeof options === 'function' && callback === undefined) { callback = options; options = {}; }
      options = options || {};
      if (typeof callback !== 'function') return Promise.reject(new TypeError("Argument 3 ('callback') to LockManager.request must be a function"));
      name = String(name);
      var mode = options.mode === undefined ? 'exclusive' : String(options.mode);
      if (mode !== 'exclusive' && mode !== 'shared') return Promise.reject(new TypeError('Type error'));
      if (name.charAt(0) === '-') return Promise.reject(domErr("Lock name cannot start with '-'", 'NotSupportedError'));
      if (options.steal && options.ifAvailable) return Promise.reject(domErr("The 'steal' and 'ifAvailable' options cannot be used together", 'NotSupportedError'));
      if (options.steal && mode !== 'exclusive') return Promise.reject(domErr("The 'steal' option may only be used with 'exclusive' locks", 'NotSupportedError'));
      if (options.signal && (options.steal || options.ifAvailable)) return Promise.reject(domErr("The 'signal' option cannot be used with 'steal' or 'ifAvailable'", 'NotSupportedError'));
      var signal = options.signal;
      if (signal && signal.aborted) return Promise.reject(signal.reason);
      return new Promise(function(resolve, reject) {
        var req = { name: name, mode: mode, callback: callback, resolve: resolve, reject: reject };
        if (options.steal) {
          for (var i = held.length - 1; i >= 0; i--) if (held[i].name === name) held.splice(i, 1);
          queue.unshift(req);
        } else if (options.ifAvailable && !grantable(req)) {
          var p; try { p = Promise.resolve(callback(null)); } catch (e) { p = Promise.reject(e); }
          p.then(resolve, reject);
          return;
        } else {
          queue.push(req);
        }
        if (signal) signal.addEventListener('abort', function() {
          var k = queue.indexOf(req);
          if (k >= 0) { queue.splice(k, 1); reject(signal.reason); pump(); }
        }, { once: true });
        pump();
      });
    });
    method(LockManager.prototype, 'query', function query() {
      function info(x) { return { name: x.name, mode: x.mode, clientId: clientId }; }
      return Promise.resolve({ held: held.map(info), pending: queue.map(info) });
    });
    expose('Lock', Lock);
    expose('LockManager', LockManager);
    accessor(NP, 'locks', function() { return lm; });
    added.push('navigator.locks');
  }

  // ---- Gamepad API: no controller is ever connected to this host, so the list is empty (WebKit). ----
  if (on('gamepads') && NP && !('getGamepads' in NP)) {
    method(NP, 'getGamepads', function getGamepads() { return []; });
    added.push('navigator.getGamepads');
  }

  // ---- Media Capabilities: decoding answers from the media element's canPlayType (the host's AVFoundation rules). ----
  if (on('mediaCapabilities') && NP && !('mediaCapabilities' in NP)) {
    var MC = iface('MediaCapabilities');
    var mc = MC.make();
    function canPlay(type) {
      try { var v = document.createElement('video'); return !!type && v.canPlayType(type) !== ''; } catch (e) { return false; }
    }
    function checkConfig(c, kinds, op) {
      if (c === null || typeof c !== 'object') throw new TypeError("Argument 1 ('configuration') to MediaCapabilities." + op + ' must be an object');
      if (c.type === undefined) throw new TypeError("Member MediaConfiguration.type is required and must be an instance of " + (op === 'decodingInfo' ? 'MediaDecodingType' : 'MediaEncodingType'));
      if (kinds.indexOf(String(c.type)) < 0) throw new TypeError('Type error');
      if (!c.audio && !c.video) throw new TypeError('The configuration must have an audio or a video field');
      if (c.video && (!c.video.contentType || !(c.video.width > 0) || !(c.video.height > 0) || !(c.video.bitrate > 0) || !c.video.framerate))
        throw new TypeError('The video configuration is not valid');
      if (c.audio && !c.audio.contentType) throw new TypeError('The audio configuration is not valid');
    }
    method(MC.prototype, 'decodingInfo', function decodingInfo(c) {
      try { checkConfig(c, ['file', 'media-source', 'webrtc'], 'decodingInfo'); } catch (e) { return Promise.reject(e); }
      var ok = (!c.video || canPlay(c.video.contentType)) && (!c.audio || canPlay(c.audio.contentType));
      return Promise.resolve({ supported: ok, smooth: ok, powerEfficient: ok, configuration: c });
    });
    method(MC.prototype, 'encodingInfo', function encodingInfo(c) {
      try { checkConfig(c, ['record', 'webrtc'], 'encodingInfo'); } catch (e) { return Promise.reject(e); }
      // No encoder (MediaRecorder / WebRTC) runs in this host.
      return Promise.resolve({ supported: false, smooth: false, powerEfficient: false, configuration: c });
    });
    expose('MediaCapabilities', MC);
    accessor(NP, 'mediaCapabilities', function() { return mc; });
    added.push('navigator.mediaCapabilities');
  }

  // ---- Screen Wake Lock: keeps the device's idle timer off while a sentinel is held and the page visible. ----
  if (on('wakeLock') && NP && !('wakeLock' in NP) && typeof g.EventTarget === 'function' && native && native.wakeLock) {
    var sentinels = [], sentinelState = new WeakMap();
    var WLS = iface('WakeLockSentinel', g.EventTarget);
    accessor(WLS.prototype, 'released', function() { return brand(sentinelState, this, 'WakeLockSentinel.released').released; });
    accessor(WLS.prototype, 'type', function() { brand(sentinelState, this, 'WakeLockSentinel.type'); return 'screen'; });
    accessor(WLS.prototype, 'onrelease', function() { return brand(sentinelState, this, 'WakeLockSentinel.onrelease').onrelease || null; },
      function(f) { brand(sentinelState, this, 'WakeLockSentinel.onrelease').onrelease = typeof f === 'function' ? f : null; });
    function dropSentinel(s) {
      var st = sentinelState.get(s);
      if (!st || st.released) return;
      st.released = true;
      var i = sentinels.indexOf(s); if (i >= 0) sentinels.splice(i, 1);
      if (sentinels.length === 0) native.wakeLock(false);
      var e = new Event('release');
      if (st.onrelease) { try { st.onrelease.call(s, e); } catch (x) { setTimeout(function() { throw x; }, 0); } }
      s.dispatchEvent(e);
    }
    method(WLS.prototype, 'release', function release() { var s = this; brand(sentinelState, s, 'WakeLockSentinel.release'); dropSentinel(s); return Promise.resolve(); });
    var WL = iface('WakeLock');
    var wl = WL.make();
    method(WL.prototype, 'request', function request(type) {
      type = type === undefined ? 'screen' : String(type);
      if (type !== 'screen') return Promise.reject(new TypeError('Type error'));
      if (document.visibilityState !== 'visible') return Promise.reject(domErr('The document is not visible', 'NotAllowedError'));
      var s = new g.EventTarget();
      Object.setPrototypeOf(s, WLS.prototype);
      sentinelState.set(s, { released: false, onrelease: null });
      sentinels.push(s);
      native.wakeLock(true);
      return Promise.resolve(s);
    });
    document.addEventListener('visibilitychange', function() {
      if (document.visibilityState !== 'visible') sentinels.slice().forEach(dropSentinel);
    });
    g.addEventListener('pagehide', function() { sentinels.slice().forEach(dropSentinel); });
    expose('WakeLock', WL);
    expose('WakeLockSentinel', WLS);
    accessor(NP, 'wakeLock', function() { return wl; });
    added.push('navigator.wakeLock');
  }

  // ---- Geolocation without a location permission: the app asks for no location permission, so every request ends as
  // Safari's does after the user denies it: the error callback, from a task, with PERMISSION_DENIED.
  if (on('geolocation') && NP && !('geolocation' in NP)) {
    var GPE = illegal('GeolocationPositionError');
    [['PERMISSION_DENIED', 1], ['POSITION_UNAVAILABLE', 2], ['TIMEOUT', 3]].forEach(function(c) {
      Object.defineProperty(GPE, c[0], { value: c[1], enumerable: true });
      Object.defineProperty(GPE.prototype, c[0], { value: c[1], enumerable: true });
    });
    var gpeState = new WeakMap();
    accessor(GPE.prototype, 'code', function() { return brand(gpeState, this, 'GeolocationPositionError.code').code; });
    accessor(GPE.prototype, 'message', function() { return brand(gpeState, this, 'GeolocationPositionError.message').message; });
    function denied() { var e = Object.create(GPE.prototype); gpeState.set(e, { code: 1, message: 'User denied Geolocation' }); return e; }
    var Geo = illegal('Geolocation');
    var watchID = 0;
    function deny(error) { if (typeof error === 'function') setTimeout(function() { error(denied()); }, 0); }
    method(Geo.prototype, 'getCurrentPosition', function getCurrentPosition(success, error, options) {
      if (typeof success !== 'function') throw new TypeError("Argument 1 ('successCallback') to Geolocation.getCurrentPosition must be a function");
      deny(error);
    });
    method(Geo.prototype, 'watchPosition', function watchPosition(success, error, options) {
      if (typeof success !== 'function') throw new TypeError("Argument 1 ('successCallback') to Geolocation.watchPosition must be a function");
      deny(error);
      return ++watchID;
    });
    method(Geo.prototype, 'clearWatch', function clearWatch(id) {});
    var geo = Object.create(Geo.prototype);
    expose('Geolocation', Geo);
    expose('GeolocationPositionError', GPE);
    accessor(NP, 'geolocation', function() { return geo; });
    added.push('navigator.geolocation');
  }

  // ---- Speech synthesis (Web Speech API) over the system speech synthesizer: voices are the device's, utterances
  // queue in the page and the synthesizer's start / boundary / pause / resume / end events come back as events. ----
  if (on('speech') && !has('speechSynthesis') && typeof g.EventTarget === 'function' && native && native.speak) {
    var voiceState = new WeakMap();
    var SSV = illegal('SpeechSynthesisVoice');
    ['voiceURI', 'name', 'lang', 'localService', 'default'].forEach(function(k) {
      accessor(SSV.prototype, k, function() { return brand(voiceState, this, 'SpeechSynthesisVoice.' + k)[k]; });
    });
    var voices = null;
    function voiceList() {
      if (voices) return voices;
      var raw = [];
      try { raw = JSON.parse(native.speechVoices()); } catch (e) {}
      voices = raw.map(function(r) { var v = Object.create(SSV.prototype); voiceState.set(v, { voiceURI: r[0], name: r[1], lang: r[2], localService: !!r[3], 'default': !!r[4] }); return v; });
      return voices;
    }
    var uttState = new WeakMap();
    var UTT_EVENTS = ['start', 'end', 'error', 'pause', 'resume', 'mark', 'boundary'];
    var SSU = class SpeechSynthesisUtterance extends g.EventTarget {
      constructor(text) {
        super();
        uttState.set(this, { text: text === undefined ? '' : String(text), lang: '', voice: null, volume: 1, rate: 1, pitch: 1, handlers: {} });
      }
    };
    function uttProp(k, conv) {
      accessor(SSU.prototype, k, function() { return brand(uttState, this, 'SpeechSynthesisUtterance.' + k)[k]; },
        function(v) { brand(uttState, this, 'SpeechSynthesisUtterance.' + k)[k] = conv(v); });
    }
    uttProp('text', String); uttProp('lang', String);
    uttProp('voice', function(v) { if (v !== null && !voiceState.has(v)) throw new TypeError("The provided value is not of type 'SpeechSynthesisVoice'"); return v; });
    uttProp('volume', Number); uttProp('rate', Number); uttProp('pitch', Number);
    UTT_EVENTS.forEach(function(t) {
      accessor(SSU.prototype, 'on' + t, function() { return brand(uttState, this, 'SpeechSynthesisUtterance.on' + t).handlers[t] || null; },
        function(f) { brand(uttState, this, 'SpeechSynthesisUtterance.on' + t).handlers[t] = typeof f === 'function' ? f : null; });
    });
    tagged(SSU.prototype, 'SpeechSynthesisUtterance');
    var sseState = new WeakMap();
    var SSE = class SpeechSynthesisEvent extends Event {
      constructor(type, init) {
        if (arguments.length < 2) throw new TypeError('Not enough arguments');
        super(type, init);
        if (!init || !uttState.has(init.utterance)) throw new TypeError('Member SpeechSynthesisEventInit.utterance is required and must be an instance of SpeechSynthesisUtterance');
        sseState.set(this, { utterance: init.utterance, charIndex: init.charIndex >>> 0, charLength: init.charLength >>> 0, elapsedTime: +init.elapsedTime || 0, name: init.name === undefined ? '' : String(init.name), error: init.error });
      }
    };
    ['utterance', 'charIndex', 'charLength', 'elapsedTime', 'name'].forEach(function(k) { accessor(SSE.prototype, k, function() { return brand(sseState, this, 'SpeechSynthesisEvent.' + k)[k]; }); });
    tagged(SSE.prototype, 'SpeechSynthesisEvent');
    var SSEE = class SpeechSynthesisErrorEvent extends SSE {
      constructor(type, init) {
        super(type, init);
        if (init.error === undefined) throw new TypeError('Member SpeechSynthesisErrorEventInit.error is required and must be an instance of SpeechSynthesisErrorCode');
      }
    };
    accessor(SSEE.prototype, 'error', function() { return brand(sseState, this, 'SpeechSynthesisErrorEvent.error').error; });
    tagged(SSEE.prototype, 'SpeechSynthesisErrorEvent');
    var SS = iface('SpeechSynthesis', g.EventTarget);
    var synth = new g.EventTarget();
    Object.setPrototypeOf(synth, SS.prototype);
    var sq = [], current = null, currentID = 0, nextID = 0, startedAt = 0, synthPaused = false, synthHandlers = { voiceschanged: null };
    function fireUtt(u, type, extra) {
      var init = { utterance: u, charIndex: extra && extra.charIndex || 0, charLength: extra && extra.charLength || 0, elapsedTime: (now() - startedAt) / 1000, name: extra && extra.name || '' };
      var e;
      if (type === 'error') { init.error = extra.error; e = new SSEE('error', init); } else e = new SSE(type, init);
      var h = uttState.get(u).handlers[type];
      if (h) { try { h.call(u, e); } catch (x) { setTimeout(function() { throw x; }, 0); } }
      u.dispatchEvent(e);
    }
    function speakNext() {
      if (current || synthPaused || sq.length === 0) return;
      current = sq.shift();
      var st = uttState.get(current);
      currentID = ++nextID;
      var voice = st.voice ? voiceState.get(st.voice).voiceURI : '';
      if (!native.speak(currentID, st.text, st.lang || (navigator.language || ''), voice, st.rate, st.pitch, st.volume)) {
        var failed = current; current = null;
        fireUtt(failed, 'error', { error: 'synthesis-unavailable' });
        speakNext();
      }
    }
    native.speechCallback(function(id, type, charIndex, charLength) {
      if (id !== currentID || !current) return;
      var u = current;
      if (type === 'start') { startedAt = now(); fireUtt(u, 'start'); }
      else if (type === 'boundary') fireUtt(u, 'boundary', { charIndex: charIndex, charLength: charLength, name: 'word' });
      else if (type === 'pause') fireUtt(u, 'pause');
      else if (type === 'resume') fireUtt(u, 'resume');
      else if (type === 'end' || type === 'cancel') {
        current = null; currentID = 0;
        if (type === 'end') fireUtt(u, 'end'); else fireUtt(u, 'error', { error: 'interrupted' });
        speakNext();
      }
    });
    accessor(SS.prototype, 'pending', function() { return sq.length > 0; });
    accessor(SS.prototype, 'speaking', function() { return !!current; });
    accessor(SS.prototype, 'paused', function() { return synthPaused; });
    accessor(SS.prototype, 'onvoiceschanged', function() { return synthHandlers.voiceschanged; }, function(f) { synthHandlers.voiceschanged = typeof f === 'function' ? f : null; });
    method(SS.prototype, 'speak', function speak(u) {
      if (!uttState.has(u)) throw new TypeError("Argument 1 ('utterance') to SpeechSynthesis.speak must be an instance of SpeechSynthesisUtterance");
      sq.push(u); speakNext();
    });
    method(SS.prototype, 'cancel', function cancel() {
      var dropped = sq.splice(0, sq.length);
      if (current) native.speechControl('cancel');
      dropped.forEach(function(u) { fireUtt(u, 'error', { error: 'canceled' }); });
    });
    method(SS.prototype, 'pause', function pause() { if (synthPaused) return; synthPaused = true; if (current) native.speechControl('pause'); });
    method(SS.prototype, 'resume', function resume() { if (!synthPaused) return; synthPaused = false; if (current) native.speechControl('resume'); else speakNext(); });
    method(SS.prototype, 'getVoices', function getVoices() { return voiceList().slice(); });
    g.addEventListener('pagehide', function() { sq.length = 0; if (current) native.speechControl('cancel'); });
    expose('SpeechSynthesis', SS);
    expose('SpeechSynthesisUtterance', SSU);
    expose('SpeechSynthesisVoice', SSV);
    expose('SpeechSynthesisEvent', SSE);
    expose('SpeechSynthesisErrorEvent', SSEE);
    accessor(g, 'speechSynthesis', function() { return synth; });
    added.push('speechSynthesis');
  }

  // ---- Web Share: navigator.share presents the system share sheet (needs transient activation; one share at a time;
  // files are not handed to the sheet here, so data with files cannot be shared); canShare answers the same rules. ----
  if (on('share') && NP && !('share' in NP) && native && native.share) {
    var sharing = false;
    function shareable(data) {
      if (data === undefined || data === null || typeof data !== 'object') return null;
      var hasFiles = data.files !== undefined && data.files !== null && Array.prototype.slice.call(data.files).length > 0;
      if (hasFiles) return null;
      if (data.title === undefined && data.text === undefined && data.url === undefined) return null;
      var url = '';
      if (data.url !== undefined) { try { url = new URL(String(data.url), document.baseURI).href; } catch (e) { return null; } if (!/^https?:/i.test(url)) return null; }
      return { title: data.title === undefined ? '' : String(data.title), text: data.text === undefined ? '' : String(data.text), url: url };
    }
    method(NP, 'canShare', function canShare(data) { return shareable(data) !== null; });
    method(NP, 'share', function share(data) {
      if (document.visibilityState !== 'visible') return Promise.reject(domErr('The document is not visible', 'InvalidStateError'));
      if (sharing) return Promise.reject(domErr('A share is already in progress', 'InvalidStateError'));
      var d = shareable(data);
      if (!d) {
        if (data && data.files && Array.prototype.slice.call(data.files).length > 0) return Promise.reject(domErr(notAllowed, 'NotAllowedError'));
        return Promise.reject(new TypeError('Type error'));
      }
      if (!transientActive()) return Promise.reject(domErr(notAllowed, 'NotAllowedError'));
      activation.last = -Infinity;   // share consumes the activation
      sharing = true;
      return new Promise(function(resolve, reject) {
        var started = native.share(d.title, d.text, d.url, function(done) {
          sharing = false;
          if (done) resolve(); else reject(domErr('Share canceled', 'AbortError'));
        });
        if (!started) { sharing = false; reject(domErr(notAllowed, 'NotAllowedError')); }
      });
    });
    added.push('navigator.share');
  }

  // ---- ImageBitmap + createImageBitmap over a detached canvas (Just draws canvas elements): image / canvas / video /
  // ImageBitmap / ImageData / Blob sources, a source rectangle, resizeWidth / resizeHeight, imageOrientation flipY;
  // drawImage, createPattern and WebGL texImage2D / texSubImage2D take the bitmap. ----
  if (on('imageBitmap') && !has('createImageBitmap') && g.HTMLCanvasElement && g.CanvasRenderingContext2D) {
    var bmState = new WeakMap();
    var IB = iface('ImageBitmap');
    accessor(IB.prototype, 'width', function() { var s = brand(bmState, this, 'ImageBitmap.width'); return s.canvas ? s.canvas.width : 0; });
    accessor(IB.prototype, 'height', function() { var s = brand(bmState, this, 'ImageBitmap.height'); return s.canvas ? s.canvas.height : 0; });
    method(IB.prototype, 'close', function close() { brand(bmState, this, 'ImageBitmap.close').canvas = null; });
    function bitmapCanvas(v) {
      var s = v !== null && typeof v === 'object' ? bmState.get(v) : null;
      if (!s) return v;
      if (!s.canvas) throw domErr('The image source is detached', 'InvalidStateError');
      return s.canvas;
    }
    var bad = function() { return domErr('The source image could not be decoded.', 'InvalidStateError'); };
    function loadImage(img) {
      if (img.complete && img.naturalWidth > 0) return Promise.resolve(img);
      if (typeof img.decode === 'function') return img.decode().then(function() { return img; }, function() { throw bad(); });
      return new Promise(function(res, rej) { img.addEventListener('load', function() { res(img); }); img.addEventListener('error', function() { rej(bad()); }); });
    }
    function sourceOf(src) {
      var tagName = src && src.nodeType === 1 ? String(src.localName) : '';
      if (bmState.has(src)) { var c0 = bitmapCanvas(src); return Promise.resolve({ el: c0, w: c0.width, h: c0.height }); }
      if (tagName === 'img') return loadImage(src).then(function(i) { return { el: i, w: i.naturalWidth, h: i.naturalHeight }; });
      if (tagName === 'canvas') {
        if (src.width === 0 || src.height === 0) return Promise.reject(domErr('The source canvas is empty', 'InvalidStateError'));
        return Promise.resolve({ el: src, w: src.width, h: src.height });
      }
      if (tagName === 'video') {
        if (src.readyState < 2) return Promise.reject(domErr('The video element has no data', 'InvalidStateError'));
        return Promise.resolve({ el: src, w: src.videoWidth, h: src.videoHeight });
      }
      if (typeof g.ImageData === 'function' && src instanceof g.ImageData) {
        var c1 = document.createElement('canvas'); c1.width = src.width; c1.height = src.height;
        c1.getContext('2d').putImageData(src, 0, 0);
        return Promise.resolve({ el: c1, w: src.width, h: src.height });
      }
      if (typeof g.Blob === 'function' && src instanceof g.Blob) {
        // The image loader here does not read blob: URLs, so the bytes go in as a data: URL.
        return src.arrayBuffer().then(function(buf) {
          var bytes = new Uint8Array(buf), bin = '';
          for (var i = 0; i < bytes.length; i += 8192) bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
          var img = new Image();
          img.src = 'data:' + (src.type || 'application/octet-stream') + ';base64,' + btoa(bin);
          return loadImage(img);
        }).then(function(i) { return { el: i, w: i.naturalWidth, h: i.naturalHeight }; }, function() { throw bad(); });
      }
      return Promise.reject(new TypeError("Argument 1 ('image') to Window.createImageBitmap must be an instance of HTMLImageElement, HTMLCanvasElement, HTMLVideoElement, ImageBitmap, ImageData or Blob"));
    }
    method(g, 'createImageBitmap', function createImageBitmap(image, a, b, c, d, e) {
      if (arguments.length < 1) return Promise.reject(new TypeError('Not enough arguments'));
      var rect = null, options = a;
      if (arguments.length >= 5) {
        rect = { x: Math.trunc(+a || 0), y: Math.trunc(+b || 0), w: Math.trunc(+c || 0), h: Math.trunc(+d || 0) };
        options = e;
        if (rect.w === 0 || rect.h === 0) return Promise.reject(new RangeError('Cannot create ImageBitmap with a width or height of 0'));
      }
      options = options || {};
      if (options.resizeWidth === 0 || options.resizeHeight === 0) return Promise.reject(domErr('Cannot create ImageBitmap with a width or height of 0', 'InvalidStateError'));
      return sourceOf(image).then(function(s) {
        var r = rect || { x: 0, y: 0, w: s.w, h: s.h };
        if (r.w < 0) { r.x += r.w; r.w = -r.w; }
        if (r.h < 0) { r.y += r.h; r.h = -r.h; }
        var ow = options.resizeWidth, oh = options.resizeHeight;
        if (ow === undefined && oh !== undefined) ow = Math.ceil(r.w * oh / r.h);
        if (oh === undefined && ow !== undefined) oh = Math.ceil(r.h * ow / r.w);
        ow = ow === undefined ? r.w : ow >>> 0; oh = oh === undefined ? r.h : oh >>> 0;
        var canvas = document.createElement('canvas'); canvas.width = ow; canvas.height = oh;
        var ctx = canvas.getContext('2d');
        if (options.imageOrientation === 'flipY') { ctx.translate(0, oh); ctx.scale(1, -1); }
        ctx.drawImage(s.el, r.x, r.y, r.w, r.h, 0, 0, ow, oh);
        var bm = IB.make();
        bmState.set(bm, { canvas: canvas });
        return bm;
      });
    });
    function unwrapArgs(proto, names) {
      names.forEach(function(n) {
        var f = proto && proto[n];
        if (typeof f !== 'function') return;
        var w = { [n]: function() {
          var args = Array.prototype.slice.call(arguments);
          for (var i = 0; i < args.length; i++) if (args[i] !== null && typeof args[i] === 'object' && bmState.has(args[i])) args[i] = bitmapCanvas(args[i]);
          return f.apply(this, args);
        } }[n];
        def(w, 'length', f.length);
        Object.defineProperty(proto, n, { value: w, writable: true, enumerable: true, configurable: true });
      });
    }
    unwrapArgs(g.CanvasRenderingContext2D.prototype, ['drawImage', 'createPattern']);
    if (g.WebGLRenderingContext) unwrapArgs(g.WebGLRenderingContext.prototype, ['texImage2D', 'texSubImage2D']);
    if (g.WebGL2RenderingContext) unwrapArgs(g.WebGL2RenderingContext.prototype, ['texImage2D', 'texSubImage2D', 'texImage3D', 'texSubImage3D']);
    expose('ImageBitmap', IB);
    added.push('createImageBitmap');
  }

  // ---- Screen Orientation (screen.orientation) and window.orientation, from the viewport's aspect. ----
  if (on('orientation') && typeof g.EventTarget === 'function' && g.Screen) {
    var landscape = function() { return g.innerWidth > g.innerHeight; };
    if (!('orientation' in g.Screen.prototype)) {
      var SO = iface('ScreenOrientation', g.EventTarget);
      var so = new g.EventTarget();
      Object.setPrototypeOf(so, SO.prototype);
      var soState = { onchange: null, landscape: landscape() };
      accessor(SO.prototype, 'type', function() { return landscape() ? 'landscape-primary' : 'portrait-primary'; });
      accessor(SO.prototype, 'angle', function() { return landscape() ? 90 : 0; });
      accessor(SO.prototype, 'onchange', function() { return soState.onchange; }, function(f) { soState.onchange = typeof f === 'function' ? f : null; });
      method(SO.prototype, 'lock', function lock(o) {
        if (arguments.length < 1) return Promise.reject(new TypeError('Not enough arguments'));
        return Promise.reject(domErr('Screen orientation locking is not supported', 'NotSupportedError'));
      });
      method(SO.prototype, 'unlock', function unlock() {});
      g.addEventListener('resize', function() {
        var l = landscape();
        if (l === soState.landscape) return;
        soState.landscape = l;
        var e = new Event('change');
        if (soState.onchange) { try { soState.onchange.call(so, e); } catch (x) { setTimeout(function() { throw x; }, 0); } }
        so.dispatchEvent(e);
      });
      expose('ScreenOrientation', SO);
      accessor(g.Screen.prototype, 'orientation', function() { return so; });
      added.push('screen.orientation');
    }
    if (!('orientation' in g)) {
      accessor(g, 'orientation', function() { return landscape() ? 90 : 0; });
      added.push('orientation');
    }
  }

  // ---- Cookie Store API over the document's cookies (name / value: what document.cookie exposes). ----
  if (on('cookieStore') && !has('cookieStore') && typeof g.EventTarget === 'function') {
    var CCE = class CookieChangeEvent extends Event {
      constructor(type, init) {
        super(type, init);
        cceState.set(this, { changed: Object.freeze((init && init.changed || []).slice()), deleted: Object.freeze((init && init.deleted || []).slice()) });
      }
    };
    var cceState = new WeakMap();
    accessor(CCE.prototype, 'changed', function() { return brand(cceState, this, 'CookieChangeEvent.changed').changed; });
    accessor(CCE.prototype, 'deleted', function() { return brand(cceState, this, 'CookieChangeEvent.deleted').deleted; });
    tagged(CCE.prototype, 'CookieChangeEvent');
    var CS = iface('CookieStore', g.EventTarget);
    var store = new g.EventTarget();
    Object.setPrototypeOf(store, CS.prototype);
    var csState = { onchange: null };
    function parseCookies() {
      var out = [], s = '';
      try { s = document.cookie || ''; } catch (e) {}
      s.split(';').forEach(function(part) {
        part = part.replace(/^\s+|\s+$/g, '');
        if (!part) return;
        var i = part.indexOf('=');
        out.push(i < 0 ? { name: '', value: part } : { name: part.slice(0, i), value: part.slice(i + 1) });
      });
      return out;
    }
    function nameOf(arg, op) {
      if (arg === undefined) return undefined;
      if (typeof arg === 'object' && arg !== null) {
        if (arg.url !== undefined) {
          var u = new URL(String(arg.url), location.href);
          if (u.href.split('#')[0] !== location.href.split('#')[0]) throw new TypeError('URL must match the document URL');
        }
        return arg.name === undefined ? undefined : String(arg.name);
      }
      return String(arg);
    }
    function fireChange(changed, deleted) {
      setTimeout(function() {
        var e = new CCE('change', { changed: changed, deleted: deleted });
        if (csState.onchange) { try { csState.onchange.call(store, e); } catch (x) { setTimeout(function() { throw x; }, 0); } }
        store.dispatchEvent(e);
      }, 0);
    }
    method(CS.prototype, 'get', function get(arg) {
      try {
        if (arguments.length === 0 || (typeof arg === 'object' && arg !== null && arg.name === undefined && arg.url === undefined)) throw new TypeError('CookieStoreGetOptions must not be empty');
        var n = nameOf(arg, 'get'), list = parseCookies();
        for (var i = 0; i < list.length; i++) if (n === undefined || list[i].name === n) return Promise.resolve(list[i]);
        return Promise.resolve(null);
      } catch (e) { return Promise.reject(e); }
    });
    method(CS.prototype, 'getAll', function getAll(arg) {
      try {
        var n = nameOf(arg, 'getAll');
        return Promise.resolve(parseCookies().filter(function(c) { return n === undefined || c.name === n; }));
      } catch (e) { return Promise.reject(e); }
    });
    method(CS.prototype, 'set', function set(a, b) {
      try {
        var o = typeof a === 'object' && a !== null ? a : { name: a, value: b };
        if (typeof a !== 'object' && arguments.length < 2) throw new TypeError('Not enough arguments');
        var name = String(o.name), value = String(o.value);
        if (/[;\u0000-\u001f\u007f]/.test(name + value) || name.indexOf('=') >= 0) throw new TypeError('The cookie name and value must not contain control characters, \';\' or (in the name) \'=\'');
        if (name === '' && value.indexOf('=') >= 0) throw new TypeError("A cookie with an empty name must not have '=' in its value");
        if (/^__Host-/i.test(name) && (o.domain != null || (o.path != null && o.path !== '/'))) throw new TypeError('__Host- cookies must have no domain and path /');
        var parts = [name + '=' + value];
        parts.push('path=' + (o.path != null ? String(o.path) : '/'));
        if (o.domain != null) parts.push('domain=' + String(o.domain));
        if (o.expires != null) parts.push('expires=' + new Date(typeof o.expires === 'number' ? o.expires : o.expires.valueOf()).toUTCString());
        var ss = o.sameSite != null ? String(o.sameSite) : 'strict';
        if (['strict', 'lax', 'none'].indexOf(ss) < 0) throw new TypeError('Type error');
        parts.push('samesite=' + ss);
        if (location.protocol === 'https:') parts.push('secure');
        document.cookie = parts.join('; ');
        var expired = o.expires != null && (typeof o.expires === 'number' ? o.expires : o.expires.valueOf()) < Date.now();
        if (expired) fireChange([], [{ name: name }]); else fireChange([{ name: name, value: value }], []);
        return Promise.resolve();
      } catch (e) { return Promise.reject(e); }
    });
    method(CS.prototype, 'delete', ({ delete(a) {
      try {
        if (arguments.length < 1) throw new TypeError('Not enough arguments');
        var o = typeof a === 'object' && a !== null ? a : { name: a };
        var name = String(o.name);
        var had = parseCookies().some(function(c) { return c.name === name; });
        var parts = [name + '=', 'expires=Thu, 01 Jan 1970 00:00:00 GMT', 'path=' + (o.path != null ? String(o.path) : '/')];
        if (o.domain != null) parts.push('domain=' + String(o.domain));
        document.cookie = parts.join('; ');
        if (had) fireChange([], [{ name: name }]);
        return Promise.resolve();
      } catch (e) { return Promise.reject(e); }
    } }).delete);
    accessor(CS.prototype, 'onchange', function() { return csState.onchange; }, function(f) { csState.onchange = typeof f === 'function' ? f : null; });
    expose('CookieStore', CS);
    expose('CookieChangeEvent', CCE);
    accessor(g, 'cookieStore', function() { return store; });
    added.push('cookieStore');
  }

  // ---- Trusted Types (no CSP enforcement in this host: sinks take strings; policies and brands are real). ----
  if (on('trustedTypes') && !has('trustedTypes')) {
    var tvalue = new WeakMap();
    function trustedClass(name) {
      var C = illegal(name);
      method(C.prototype, 'toString', function toString() { if (!tvalue.has(this)) throw new TypeError('Can only call ' + name + '.toString on instances of ' + name); return tvalue.get(this).v; });
      method(C.prototype, 'toJSON', function toJSON() { if (!tvalue.has(this)) throw new TypeError('Can only call ' + name + '.toJSON on instances of ' + name); return tvalue.get(this).v; });
      return C;
    }
    var THTML = trustedClass('TrustedHTML'), TScript = trustedClass('TrustedScript'), TURL = trustedClass('TrustedScriptURL');
    def(THTML, 'fromLiteral', function fromLiteral(t) { return mint(THTML, literal(t)); });
    def(TScript, 'fromLiteral', function fromLiteral(t) { return mint(TScript, literal(t)); });
    def(TURL, 'fromLiteral', function fromLiteral(t) { return mint(TURL, literal(t)); });
    function literal(t) {
      if (!Array.isArray(t) || !Array.isArray(t.raw) || t.length !== 1 || !Object.isFrozen(t)) throw new TypeError('Template literal expected');
      return t[0];
    }
    function mint(C, v) { var o = Object.create(C.prototype); tvalue.set(o, { v: String(v), C: C }); return o; }
    function isA(C, v) { var s = v !== null && typeof v === 'object' ? tvalue.get(v) : null; return !!s && s.C === C; }
    var policyState = new WeakMap();
    var TTP = illegal('TrustedTypePolicy');
    accessor(TTP.prototype, 'name', function() { return brand(policyState, this, 'TrustedTypePolicy.name').name; });
    function policyOp(op, C) {
      return function(input) {
        var st = policyState.get(this);
        if (!st) throw new TypeError('Can only call TrustedTypePolicy.' + op + ' on instances of TrustedTypePolicy');
        var f = st.options[op];
        if (typeof f !== 'function') throw new TypeError("Policy " + st.name + "'s TrustedTypePolicyOptions did not specify a '" + op + "' member.");
        var args = Array.prototype.slice.call(arguments, 1);
        var r = Reflect.apply(f, undefined, [String(input)].concat(args));
        return mint(C, r === undefined || r === null ? '' : r);
      };
    }
    method(TTP.prototype, 'createHTML', policyOp('createHTML', THTML));
    method(TTP.prototype, 'createScript', policyOp('createScript', TScript));
    method(TTP.prototype, 'createScriptURL', policyOp('createScriptURL', TURL));
    var TTPF = illegal('TrustedTypePolicyFactory');
    var factory = Object.create(TTPF.prototype), defaultPolicy = null;
    method(TTPF.prototype, 'createPolicy', function createPolicy(name, options) {
      if (arguments.length < 1) throw new TypeError('Not enough arguments');
      name = String(name);
      var opts = {};
      if (options != null) ['createHTML', 'createScript', 'createScriptURL'].forEach(function(k) { if (options[k] != null) opts[k] = options[k]; });
      if (name === 'default' && defaultPolicy) throw new TypeError('Policy with name "default" already exists.');
      var p = Object.create(TTP.prototype);
      policyState.set(p, { name: name, options: opts });
      if (name === 'default') defaultPolicy = p;
      return p;
    });
    method(TTPF.prototype, 'isHTML', function isHTML(v) { return isA(THTML, v); });
    method(TTPF.prototype, 'isScript', function isScript(v) { return isA(TScript, v); });
    method(TTPF.prototype, 'isScriptURL', function isScriptURL(v) { return isA(TURL, v); });
    var emptyHTML = mint(THTML, ''), emptyScript = mint(TScript, '');
    accessor(TTPF.prototype, 'emptyHTML', function() { return emptyHTML; });
    accessor(TTPF.prototype, 'emptyScript', function() { return emptyScript; });
    accessor(TTPF.prototype, 'defaultPolicy', function() { return defaultPolicy; });
    var HTMLNS = 'http://www.w3.org/1999/xhtml', SVGNS = 'http://www.w3.org/2000/svg';
    method(TTPF.prototype, 'getAttributeType', function getAttributeType(tagName, attribute, elementNs, attrNs) {
      var tag = String(tagName).toLowerCase(), attr = String(attribute).toLowerCase();
      var ens = elementNs == null || elementNs === '' ? HTMLNS : String(elementNs), ans = attrNs == null || attrNs === '' ? null : String(attrNs);
      if (ans === null && /^on/.test(attr)) return 'TrustedScript';
      if (ens === HTMLNS && ans === null) {
        if (tag === 'iframe' && attr === 'srcdoc') return 'TrustedHTML';
        if (tag === 'script' && attr === 'src') return 'TrustedScriptURL';
      }
      if (ens === SVGNS && tag === 'script' && attr === 'href' && (ans === null || ans === 'http://www.w3.org/1999/xlink')) return 'TrustedScriptURL';
      return null;
    });
    method(TTPF.prototype, 'getPropertyType', function getPropertyType(tagName, property, elementNs) {
      var tag = String(tagName).toLowerCase(), prop = String(property);
      var ens = elementNs == null || elementNs === '' ? HTMLNS : String(elementNs);
      if (prop === 'innerHTML' || prop === 'outerHTML') return 'TrustedHTML';
      if (ens === HTMLNS) {
        if (tag === 'iframe' && prop === 'srcdoc') return 'TrustedHTML';
        if (tag === 'script' && (prop === 'innerText' || prop === 'textContent' || prop === 'text')) return 'TrustedScript';
        if (tag === 'script' && prop === 'src') return 'TrustedScriptURL';
      }
      return null;
    });
    expose('TrustedHTML', THTML);
    expose('TrustedScript', TScript);
    expose('TrustedScriptURL', TURL);
    expose('TrustedTypePolicy', TTP);
    expose('TrustedTypePolicyFactory', TTPF);
    accessor(g, 'trustedTypes', function() { return factory; });
    added.push('trustedTypes');
  }

  // ---- DOMQuad (Geometry Interfaces §5) over the engine's DOMPoint / DOMRect. ----
  if (on('domQuad') && !has('DOMQuad') && typeof g.DOMPoint === 'function' && typeof g.DOMRect === 'function') {
    var quadPts = new WeakMap();
    var pt = function(p) { p = p || {}; return new DOMPoint(p.x === undefined ? 0 : p.x, p.y === undefined ? 0 : p.y, p.z === undefined ? 0 : p.z, p.w === undefined ? 1 : p.w); };
    var DOMQuad = function DOMQuad(p1, p2, p3, p4) {
      if (!(this instanceof DOMQuad)) throw new TypeError("Constructor requires 'new' operator");
      quadPts.set(this, [pt(p1), pt(p2), pt(p3), pt(p4)]);
    };
    ['p1', 'p2', 'p3', 'p4'].forEach(function(k, i) { accessor(DOMQuad.prototype, k, function() { return brand(quadPts, this, 'DOMQuad.' + k)[i]; }); });
    method(DOMQuad.prototype, 'getBounds', function getBounds() {
      var p = brand(quadPts, this, 'DOMQuad.getBounds');
      var xs = p.map(function(q) { return q.x; }), ys = p.map(function(q) { return q.y; });
      var minX = Math.min.apply(null, xs), minY = Math.min.apply(null, ys);
      return new DOMRect(minX, minY, Math.max.apply(null, xs) - minX, Math.max.apply(null, ys) - minY);
    });
    method(DOMQuad.prototype, 'toJSON', function toJSON() {
      var p = brand(quadPts, this, 'DOMQuad.toJSON');
      function j(q) { return { x: q.x, y: q.y, z: q.z, w: q.w }; }
      return { p1: j(p[0]), p2: j(p[1]), p3: j(p[2]), p4: j(p[3]) };
    });
    def(DOMQuad, 'fromRect', function fromRect(r) {
      r = r || {};
      var x = r.x || 0, y = r.y || 0, w = r.width || 0, h = r.height || 0;
      return new DOMQuad({ x: x, y: y }, { x: x + w, y: y }, { x: x + w, y: y + h }, { x: x, y: y + h });
    });
    def(DOMQuad, 'fromQuad', function fromQuad(q) { q = q || {}; return new DOMQuad(q.p1, q.p2, q.p3, q.p4); });
    tagged(DOMQuad.prototype, 'DOMQuad');
    expose('DOMQuad', DOMQuad);
  }

  // ---- DataTransfer / DataTransferItem / DataTransferItemList / FileList (HTML §6.11.3): a constructed data store. ----
  if (on('dataTransfer') && !has('DataTransfer')) {
    var dtState = new WeakMap(), itemState = new WeakMap(), listState = new WeakMap(), fileListState = new WeakMap();
    var FileList = iface('FileList');
    accessor(FileList.prototype, 'length', function() { return brand(fileListState, this, 'FileList.length').length; });
    method(FileList.prototype, 'item', function item(i) { var f = brand(fileListState, this, 'FileList.item'); return f[i >>> 0] || null; });
    FileList.prototype[Symbol.iterator] = function() { return brand(fileListState, this, 'FileList')[Symbol.iterator](); };
    function makeFileList(files) {
      var l = FileList.make();
      fileListState.set(l, files);
      for (var i = 0; i < files.length; i++) Object.defineProperty(l, i, { value: files[i], enumerable: true, configurable: true });
      return l;
    }
    var DTI = iface('DataTransferItem');
    accessor(DTI.prototype, 'kind', function() { var s = brand(itemState, this, 'DataTransferItem.kind'); return s.store.entries.indexOf(s.entry) < 0 ? '' : s.entry.kind; });
    accessor(DTI.prototype, 'type', function() { var s = brand(itemState, this, 'DataTransferItem.type'); return s.store.entries.indexOf(s.entry) < 0 ? '' : s.entry.type; });
    method(DTI.prototype, 'getAsString', function getAsString(callback) {
      var s = brand(itemState, this, 'DataTransferItem.getAsString');
      if (typeof callback !== 'function' || s.entry.kind !== 'string' || s.store.entries.indexOf(s.entry) < 0) return;
      var data = s.entry.data;
      setTimeout(function() { callback(data); }, 0);
    });
    method(DTI.prototype, 'getAsFile', function getAsFile() {
      var s = brand(itemState, this, 'DataTransferItem.getAsFile');
      return s.entry.kind === 'file' && s.store.entries.indexOf(s.entry) >= 0 ? s.entry.data : null;
    });
    var DTIL = iface('DataTransferItemList');
    function itemFor(store, entry) {
      if (!entry.item) { entry.item = DTI.make(); itemState.set(entry.item, { store: store, entry: entry }); }
      return entry.item;
    }
    function syncIndexes(list, store) {
      var n = listState.get(list).shown || 0;
      for (var i = 0; i < n; i++) delete list[i];
      store.entries.forEach(function(e, k) { Object.defineProperty(list, k, { value: itemFor(store, e), enumerable: true, configurable: true }); });
      listState.get(list).shown = store.entries.length;
    }
    accessor(DTIL.prototype, 'length', function() { return brand(listState, this, 'DataTransferItemList.length').store.entries.length; });
    method(DTIL.prototype, 'add', function add(data, type) {
      var st = brand(listState, this, 'DataTransferItemList.add'), store = st.store, e;
      if (typeof File === 'function' && data instanceof File) e = { kind: 'file', type: data.type, data: data };
      else {
        if (arguments.length < 2) throw new TypeError('Not enough arguments');
        var t = String(type).toLowerCase();
        if (store.entries.some(function(x) { return x.kind === 'string' && x.type === t; }))
          throw domErr('An item already exists for type \'' + t + '\'.', 'NotSupportedError');
        e = { kind: 'string', type: t, data: String(data) };
      }
      store.entries.push(e);
      syncIndexes(this, store);
      return itemFor(store, e);
    });
    method(DTIL.prototype, 'remove', function remove(i) {
      var st = brand(listState, this, 'DataTransferItemList.remove');
      st.store.entries.splice(i >>> 0, 1);
      syncIndexes(this, st.store);
    });
    method(DTIL.prototype, 'clear', function clear() {
      var st = brand(listState, this, 'DataTransferItemList.clear');
      st.store.entries.length = 0;
      syncIndexes(this, st.store);
    });
    function normalizeFormat(f) {
      f = String(f).toLowerCase();
      return f === 'text' ? 'text/plain' : f === 'url' ? 'text/uri-list' : f;
    }
    var DataTransfer = function DataTransfer() {
      if (!(this instanceof DataTransfer)) throw new TypeError("Constructor requires 'new' operator");
      var store = { entries: [] };
      var list = DTIL.make();
      listState.set(list, { store: store, shown: 0 });
      dtState.set(this, { store: store, list: list, dropEffect: 'none', effectAllowed: 'none' });
    };
    accessor(DataTransfer.prototype, 'dropEffect', function() { return brand(dtState, this, 'DataTransfer.dropEffect').dropEffect; },
      function(v) { v = String(v); if (['none', 'copy', 'link', 'move'].indexOf(v) >= 0) brand(dtState, this, 'DataTransfer.dropEffect').dropEffect = v; });
    accessor(DataTransfer.prototype, 'effectAllowed', function() { return brand(dtState, this, 'DataTransfer.effectAllowed').effectAllowed; },
      function(v) { v = String(v); if (['none', 'copy', 'copyLink', 'copyMove', 'link', 'linkMove', 'move', 'all', 'uninitialized'].indexOf(v) >= 0) brand(dtState, this, 'DataTransfer.effectAllowed').effectAllowed = v; });
    accessor(DataTransfer.prototype, 'items', function() { return brand(dtState, this, 'DataTransfer.items').list; });
    accessor(DataTransfer.prototype, 'types', function() {
      var s = brand(dtState, this, 'DataTransfer.types'), out = [];
      s.store.entries.forEach(function(e) { if (e.kind === 'string') out.push(e.type); });
      if (s.store.entries.some(function(e) { return e.kind === 'file'; })) out.push('Files');
      return Object.freeze(out);
    });
    accessor(DataTransfer.prototype, 'files', function() {
      var s = brand(dtState, this, 'DataTransfer.files');
      return makeFileList(s.store.entries.filter(function(e) { return e.kind === 'file'; }).map(function(e) { return e.data; }));
    });
    method(DataTransfer.prototype, 'getData', function getData(format) {
      var s = brand(dtState, this, 'DataTransfer.getData'), f = normalizeFormat(format);
      var lower = String(format).toLowerCase();
      for (var i = 0; i < s.store.entries.length; i++) {
        var e = s.store.entries[i];
        if (e.kind === 'string' && e.type === f) {
          if (lower === 'url') { var line = e.data.split(/\r?\n/).filter(function(x) { return x && x.charAt(0) !== '#'; })[0]; return line || ''; }
          return e.data;
        }
      }
      return '';
    });
    method(DataTransfer.prototype, 'setData', function setData(format, data) {
      var s = brand(dtState, this, 'DataTransfer.setData'), f = normalizeFormat(format);
      s.store.entries = s.store.entries.filter(function(e) { return !(e.kind === 'string' && e.type === f); });
      s.store.entries.push({ kind: 'string', type: f, data: String(data) });
      syncIndexes(s.list, s.store);
    });
    method(DataTransfer.prototype, 'clearData', function clearData(format) {
      var s = brand(dtState, this, 'DataTransfer.clearData');
      if (format === undefined) s.store.entries = s.store.entries.filter(function(e) { return e.kind !== 'string'; });
      else { var f = normalizeFormat(format); s.store.entries = s.store.entries.filter(function(e) { return !(e.kind === 'string' && e.type === f); }); }
      syncIndexes(s.list, s.store);
    });
    method(DataTransfer.prototype, 'setDragImage', function setDragImage(image, x, y) { brand(dtState, this, 'DataTransfer.setDragImage'); });
    tagged(DataTransfer.prototype, 'DataTransfer');
    expose('DataTransfer', DataTransfer);
    expose('DataTransferItem', DTI);
    expose('DataTransferItemList', DTIL);
    expose('FileList', FileList);
  }

  // ---- window.styleMedia (WebKit's StyleMedia: matchMedium over the media query evaluator). ----
  if (on('styleMedia') && !('styleMedia' in g) && typeof g.matchMedia === 'function') {
    var StyleMedia = illegal('StyleMedia');
    var sm = Object.create(StyleMedia.prototype);
    accessor(StyleMedia.prototype, 'type', function() { return 'screen'; });
    method(StyleMedia.prototype, 'matchMedium', function matchMedium(q) { return g.matchMedia(q === undefined ? '' : String(q)).matches; });
    accessor(g, 'styleMedia', function() { return sm; });
    added.push('styleMedia');
  }

  // ---- WebKitPoint + webkitConvertPointFromNodeToPage / FromPageToNode (WebKit: border-box origin + document scroll). ----
  if (on('webkitPoint') && !has('WebKitPoint')) {
    var WebKitPoint = function WebKitPoint(x, y) {
      if (!(this instanceof WebKitPoint)) throw new TypeError("Constructor requires 'new' operator");
      this.x = x === undefined ? 0 : +x; this.y = y === undefined ? 0 : +y;
    };
    tagged(WebKitPoint.prototype, 'WebKitPoint');
    function origin(node) {
      var r = node.getBoundingClientRect();
      return { x: r.left + (g.scrollX || 0), y: r.top + (g.scrollY || 0) };
    }
    method(g, 'webkitConvertPointFromNodeToPage', function webkitConvertPointFromNodeToPage(node, p) {
      if (!node || node.nodeType !== 1 || !p) return null;
      var o = origin(node);
      return new WebKitPoint(o.x + p.x, o.y + p.y);
    });
    method(g, 'webkitConvertPointFromPageToNode', function webkitConvertPointFromPageToNode(node, p) {
      if (!node || node.nodeType !== 1 || !p) return null;
      var o = origin(node);
      return new WebKitPoint(p.x - o.x, p.y - o.y);
    });
    expose('WebKitPoint', WebKitPoint);
    added.push('webkitConvertPoint*');
  }

  // ---- performance.navigation / PerformanceNavigation (Navigation Timing 1) from the navigation entry. ----
  if (on('perfNavigation') && g.Performance && !('navigation' in g.Performance.prototype)) {
    var PN = illegal('PerformanceNavigation');
    [['TYPE_NAVIGATE', 0], ['TYPE_RELOAD', 1], ['TYPE_BACK_FORWARD', 2], ['TYPE_RESERVED', 255]].forEach(function(c) {
      Object.defineProperty(PN, c[0], { value: c[1], enumerable: true });
      Object.defineProperty(PN.prototype, c[0], { value: c[1], enumerable: true });
    });
    var pnav = Object.create(PN.prototype);
    function navEntry() { try { return performance.getEntriesByType('navigation')[0] || null; } catch (e) { return null; } }
    accessor(PN.prototype, 'type', function() { var e = navEntry(); var t = e && e.type; return t === 'reload' ? 1 : t === 'back_forward' ? 2 : 0; });
    accessor(PN.prototype, 'redirectCount', function() { var e = navEntry(); return e && e.redirectCount || 0; });
    method(PN.prototype, 'toJSON', function toJSON() { return { type: this.type, redirectCount: this.redirectCount }; });
    accessor(g.Performance.prototype, 'navigation', function() { return pnav; });
    expose('PerformanceNavigation', PN);
  }

  // ---- Event interfaces Just lacks: constructible, init members as prototype getters (WebKit's shape). ----
  function eventClass(name, members, base, required) {
    if (!on('events') || has(name) || typeof g.Event !== 'function') return;
    var B = base || g.Event, store = new WeakMap(), keys = Object.keys(members);
    var C = class extends B {
      constructor(type, init) {
        if (arguments.length < 1) throw new TypeError('Not enough arguments');
        super(type, init);
        if (required && (!init || init[required[0]] === undefined || !(init[required[0]] instanceof required[1])))
          throw new TypeError('Member ' + name + 'Init.' + required[0] + ' is required and must be an instance of ' + required[1].name);
        var vals = {};
        for (var i = 0; i < keys.length; i++) vals[keys[i]] = init && init[keys[i]] !== undefined ? init[keys[i]] : members[keys[i]];
        store.set(this, vals);
      }
    };
    def(C, 'name', name);
    keys.forEach(function(k) { accessor(C.prototype, k, function() { return brand(store, this, name + '.' + k)[k]; }); });
    tagged(C.prototype, name);
    def(g, name, C);
    added.push(name);
  }
  eventClass('CommandEvent', { source: null, command: '' });
  eventClass('ContentVisibilityAutoStateChangeEvent', { skipped: false });
  eventClass('PageRevealEvent', { viewTransition: null });
  eventClass('PageSwapEvent', { activation: null, viewTransition: null });
  eventClass('AnimationPlaybackEvent', { currentTime: null, timelineTime: null });
  eventClass('WebGLContextEvent', { statusMessage: '' });
  eventClass('MediaEncryptedEvent', { initDataType: '', initData: null });
  if (typeof g.Blob === 'function') eventClass('BlobEvent', { data: null, timecode: 0 }, null, ['data', g.Blob]);

  // ---- ARIA reflection (ARIAMixin) and role on Element. ----
  var EP = g.Element && g.Element.prototype;
  if (on('aria') && EP && !('ariaLabel' in EP)) {
    ('Atomic AutoComplete BrailleLabel BrailleRoleDescription Busy Checked ColCount ColIndex ColIndexText ColSpan Current Description ' +
     'Disabled Expanded HasPopup Hidden Invalid KeyShortcuts Label Level Live Modal MultiLine MultiSelectable Orientation Placeholder ' +
     'PosInSet Pressed ReadOnly Relevant Required RoleDescription RowCount RowIndex RowIndexText RowSpan Selected SetSize Sort ' +
     'ValueMax ValueMin ValueNow ValueText').split(' ').forEach(function(n) {
      var attr = 'aria-' + n.toLowerCase();
      accessor(EP, 'aria' + n, function() { return this.getAttribute(attr); },
        function(v) { if (v === null || v === undefined) this.removeAttribute(attr); else this.setAttribute(attr, String(v)); });
    });
    accessor(EP, 'role', function() { return this.getAttribute('role'); },
      function(v) { if (v === null || v === undefined) this.removeAttribute('role'); else this.setAttribute('role', String(v)); });
    var explicit = new WeakMap();
    function byId(el, id) {
      var root = el.getRootNode ? el.getRootNode() : document;
      if (root && typeof root.getElementById === 'function') return root.getElementById(id);
      try { return root.querySelector('[id="' + id.replace(/["\\]/g, '\\$&') + '"]'); } catch (e) { return null; }
    }
    function sameTree(a, b) { try { return a.getRootNode() === b.getRootNode() || b.contains(a) || (b.getRootNode && a.getRootNode().host && b.getRootNode() === document); } catch (e) { return false; } }
    function refProp(prop, attr, many) {
      accessor(EP, prop, function() {
        var m = explicit.get(this), set = m && m[attr];
        if (set && this.hasAttribute(attr) && this.getAttribute(attr) === '') {
          var self = this, live = set.filter(function(x) { return x.isConnected && sameTree(x, self); });
          return many ? Object.freeze(live) : (live[0] || null);
        }
        var v = this.getAttribute(attr);
        if (v === null) return null;
        var self2 = this, ids = many ? v.split(/\s+/).filter(Boolean) : [v.trim()];
        var els = ids.map(function(id) { return byId(self2, id); }).filter(Boolean);
        return many ? Object.freeze(els) : (els[0] || null);
      }, function(v) {
        var m = explicit.get(this) || {}; explicit.set(this, m);
        if (v === null || v === undefined) { delete m[attr]; this.removeAttribute(attr); return; }
        m[attr] = many ? Array.prototype.slice.call(v) : [v];
        this.setAttribute(attr, '');
      });
    }
    refProp('ariaActiveDescendantElement', 'aria-activedescendant', false);
    refProp('ariaControlsElements', 'aria-controls', true);
    refProp('ariaDescribedByElements', 'aria-describedby', true);
    refProp('ariaDetailsElements', 'aria-details', true);
    refProp('ariaErrorMessageElements', 'aria-errormessage', true);
    refProp('ariaFlowToElements', 'aria-flowto', true);
    refProp('ariaLabelledByElements', 'aria-labelledby', true);
    refProp('ariaOwnsElements', 'aria-owns', true);
    added.push('aria*');
  }

  // ---- Element / HTMLElement members: getHTML, setHTMLUnsafe, outerText, the keyboard / autofill hints, event handlers. ----
  var HP = g.HTMLElement && g.HTMLElement.prototype;
  if (on('htmlMembers') && EP && HP) {
    var SR = g.ShadowRoot && g.ShadowRoot.prototype;
    if (!('getHTML' in EP)) {
      var getHTML = function getHTML(options) { return this.innerHTML; };
      method(EP, 'getHTML', getHTML);
      if (SR && !('getHTML' in SR)) method(SR, 'getHTML', getHTML);
      added.push('getHTML');
    }
    if (!('setHTMLUnsafe' in EP)) {
      var setHTMLUnsafe = function setHTMLUnsafe(html) { if (arguments.length < 1) throw new TypeError('Not enough arguments'); this.innerHTML = String(html); };
      method(EP, 'setHTMLUnsafe', setHTMLUnsafe);
      if (SR && !('setHTMLUnsafe' in SR)) method(SR, 'setHTMLUnsafe', setHTMLUnsafe);
      added.push('setHTMLUnsafe');
    }
    if (!('outerText' in HP)) {
      accessor(HP, 'outerText', function() { return this.innerText; }, function(v) {
        var p = this.parentNode;
        if (!p) throw domErr('Cannot set outerText on an element without a parent', 'NoModificationAllowedError');
        p.replaceChild(document.createTextNode(String(v)), this);
      });
      added.push('outerText');
    }
    function enumerated(prop, attr, values, missing, invalid, aliases) {
      if (prop in HP) return;
      accessor(HP, prop, function() {
        var v = this.getAttribute(attr);
        if (v === null) return missing;
        v = v.toLowerCase();
        if (aliases && aliases[v] !== undefined) return aliases[v];
        return values.indexOf(v) >= 0 ? v : invalid;
      }, function(v) { this.setAttribute(attr, String(v)); });
      added.push(prop);
    }
    enumerated('enterKeyHint', 'enterkeyhint', ['enter', 'done', 'go', 'next', 'previous', 'search', 'send'], '', '');
    enumerated('inputMode', 'inputmode', ['none', 'text', 'tel', 'url', 'email', 'numeric', 'decimal', 'search'], '', '');
    enumerated('autocapitalize', 'autocapitalize', ['none', 'sentences', 'words', 'characters'], '', 'sentences', { off: 'none', on: 'sentences', '': '' });
    if (!('autofocus' in HP)) {
      accessor(HP, 'autofocus', function() { return this.hasAttribute('autofocus'); }, function(v) { if (v) this.setAttribute('autofocus', ''); else this.removeAttribute('autofocus'); });
      added.push('autofocus');
    }
    if (!('autocorrect' in HP)) {
      accessor(HP, 'autocorrect', function() { var v = this.getAttribute('autocorrect'); return v === null || v.toLowerCase() !== 'off'; },
        function(v) { this.setAttribute('autocorrect', v ? 'on' : 'off'); });
      added.push('autocorrect');
    }
    // Event handler IDL attributes WebKit has on Element and Just lacks.
    var handlers = new WeakMap();
    ['focusin', 'focusout', 'beforeload'].forEach(function(type) {
      var prop = 'on' + type;
      if (prop in EP) return;
      accessor(EP, prop, function() { var m = handlers.get(this); return m && m[type] ? m[type].fn : null; }, function(fn) {
        var m = handlers.get(this) || {}; handlers.set(this, m);
        if (m[type]) { this.removeEventListener(type, m[type].listener); delete m[type]; }
        if (typeof fn !== 'function' && (typeof fn !== 'object' || fn === null)) return;
        var rec = { fn: fn, listener: function(e) {
          var f = rec.fn; if (typeof f !== 'function') return;
          var r = f.call(this, e);
          if (r === false) e.preventDefault();
        } };
        m[type] = rec;
        this.addEventListener(type, rec.listener);
      });
      added.push(prop);
    });
  }

  // ---- Pointer capture (Pointer Events §10): capture state, got / lost events, retargeting of the pointer's events. ----
  if (on('pointerCapture') && EP && !('setPointerCapture' in EP) && typeof g.PointerEvent === 'function') {
    var active = {}, capture = {}, pending = {};
    function firePC(type, el, src) {
      try {
        var e = new PointerEvent(type, { bubbles: true, composed: true, pointerId: src.pointerId, pointerType: src.pointerType, isPrimary: src.isPrimary,
          clientX: src.clientX, clientY: src.clientY, screenX: src.screenX, screenY: src.screenY });
        el.dispatchEvent(e);
      } catch (x) {}
    }
    function processPending(id, src) {
      if (!(id in pending)) return;
      var next = pending[id], cur = capture[id] || null;
      delete pending[id];
      if (cur === next) return;
      if (cur) { delete capture[id]; if (cur.isConnected) firePC('lostpointercapture', cur, src); }
      if (next) { capture[id] = next; firePC('gotpointercapture', next, src); }
    }
    var retargeting = false;
    var PTYPES = ['pointermove', 'pointerup', 'pointercancel', 'pointerover', 'pointerout', 'pointerenter', 'pointerleave', 'pointerdown'];
    PTYPES.forEach(function(type) {
      g.addEventListener(type, function(e) {
        if (retargeting || !e.isTrusted) return;
        var id = e.pointerId;
        if (type === 'pointerdown') active[id] = { type: e.pointerType };
        processPending(id, e);
        var target = capture[id];
        if (target && target !== e.target && target.isConnected && type !== 'pointerover' && type !== 'pointerout' && type !== 'pointerenter' && type !== 'pointerleave') {
          e.stopImmediatePropagation();
          var init = { bubbles: e.bubbles, cancelable: e.cancelable, composed: e.composed, pointerId: id, pointerType: e.pointerType, isPrimary: e.isPrimary,
            width: e.width, height: e.height, pressure: e.pressure, tiltX: e.tiltX, tiltY: e.tiltY, clientX: e.clientX, clientY: e.clientY,
            screenX: e.screenX, screenY: e.screenY, button: e.button, buttons: e.buttons, ctrlKey: e.ctrlKey, shiftKey: e.shiftKey, altKey: e.altKey, metaKey: e.metaKey };
          retargeting = true;
          var ok = true;
          try { ok = target.dispatchEvent(new PointerEvent(type, init)); } finally { retargeting = false; }
          if (!ok && e.cancelable) e.preventDefault();
        }
        if (type === 'pointerup' || type === 'pointercancel') {
          var held = capture[id];
          delete active[id]; delete pending[id];
          if (held) { delete capture[id]; var src = e; setTimeout(function() { if (held.isConnected) firePC('lostpointercapture', held, src); }, 0); }
        }
      }, true);
    });
    method(EP, 'setPointerCapture', function setPointerCapture(pointerId) {
      if (arguments.length < 1) throw new TypeError('Not enough arguments');
      var id = Number(pointerId);
      if (!(id in active)) throw domErr('Invalid pointer id', 'NotFoundError');
      if (!this.isConnected) throw domErr('The element is not connected', 'InvalidStateError');
      pending[id] = this;
    });
    method(EP, 'releasePointerCapture', function releasePointerCapture(pointerId) {
      if (arguments.length < 1) throw new TypeError('Not enough arguments');
      var id = Number(pointerId);
      if (!(id in active)) throw domErr('Invalid pointer id', 'NotFoundError');
      var cur = id in pending ? pending[id] : capture[id];
      if (cur === this) pending[id] = null;
    });
    method(EP, 'hasPointerCapture', function hasPointerCapture(pointerId) {
      var id = Number(pointerId);
      var cur = id in pending ? pending[id] : capture[id];
      return cur === this;
    });
    added.push('pointerCapture');
  }

  return added.join(' ');
})
"""#

    /// Pages holding a screen wake lock (the idle timer stays off while any does).
    private static let wakeLock = NSLock()
    nonisolated(unsafe) private static var wakeHolders = Set<ObjectIdentifier>()

    static func setWakeLock(_ on: Bool, holder: ObjectIdentifier) {
        wakeLock.lock()
        if on { wakeHolders.insert(holder) } else { wakeHolders.remove(holder) }
        let disabled = !wakeHolders.isEmpty
        wakeLock.unlock()
        if debug { print("[JustWebAPIs] wake lock \(on ? "on" : "off"), idle timer disabled = \(disabled)") }
        #if canImport(UIKit) && !os(watchOS)
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = disabled }
        #endif
    }

    /// Presents the share sheet over the key window's top view controller; `completion(true)` when an activity completed.
    static func presentShare(title: String, text: String, url: String, completion: @escaping @Sendable (Bool) -> Void) {
        if debug { print("[JustWebAPIs] share title=\(title.count) text=\(text.count) url=\(url)") }
        #if canImport(UIKit) && !os(watchOS)
        DispatchQueue.main.async {
            var items: [Any] = []
            let body = [title, text].filter { !$0.isEmpty }.joined(separator: "\n")
            if !body.isEmpty { items.append(body) }
            if let u = URL(string: url), !url.isEmpty { items.append(u) }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
            guard var top = window?.rootViewController else { completion(false); return }
            while let next = top.presentedViewController { top = next }
            let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
            sheet.completionWithItemsHandler = { _, completed, _, _ in completion(completed) }
            if let pop = sheet.popoverPresentationController, let view = top.view {
                pop.sourceView = view
                pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
                pop.permittedArrowDirections = []
            }
            top.present(sheet, animated: true)
        }
        #else
        completion(false)
        #endif
    }

    static func writePasteboard(_ text: String) -> Bool {
        if debug { print("[JustWebAPIs] clipboard write \(text.count) characters") }
        #if canImport(UIKit) && !os(watchOS)
        DispatchQueue.main.async { UIPasteboard.general.string = text }
        return true
        #else
        return false
        #endif
    }
}

extension JustPageHost {
    /// Installs `JustPageWebAPIs.source` in a page realm before its first script (end of boot step 5).
    /// Returns the console line to print (an install error, or the debug list), nil for none.
    func installPageWebAPIs(_ ctx: JustContext) -> (level: String, text: String)? {
        guard !JustPageWebAPIs.legacy else { return nil }
        let holder = ObjectIdentifier(self)
        let installer = ctx.eval(source: JustPageWebAPIs.source, filename: "<just-page-web-apis>")
        if installer.isException || ctx.hasException {
            let e = ctx.takeException()
            let text = "[JustWebAPIs] install threw: " + describe(e)
            ctx.release(e)
            return ("warn", text)
        }
        let native = ctx.makeObject()
        ctx.defineMethod(on: native, name: "clipboardWrite", length: 1) { c, _, args in
            c.bool(JustPageWebAPIs.writePasteboard(c.string(of: args[0]) ?? ""))
        }
        ctx.defineMethod(on: native, name: "wakeLock", length: 1) { c, _, args in
            JustPageWebAPIs.setWakeLock(c.toBool(args[0]), holder: holder)
            return c.bool(true)
        }
        let port = ctx.owner.taskPort
        #if canImport(UIKit) && !os(watchOS)
        ctx.defineMethod(on: native, name: "share", length: 4) { [weak self] c, _, args in
            guard let self else { return c.bool(false) }
            let title = c.string(of: args[0]) ?? "", text = c.string(of: args[1]) ?? "", url = c.string(of: args[2]) ?? ""
            nonisolated(unsafe) let done = c.retain(args[3])
            weak let weakContext = c
            let finish: @Sendable () -> Void = { [weak self] in self?.finishHostTask() }
            let wake: @Sendable () -> Void = { [weak self] in self?.wakeSoon() }
            JustPageWebAPIs.presentShare(title: title, text: text, url: url) { completed in
                guard port.post({ _ in
                    guard let ctx = weakContext else { return }
                    let r = ctx.call(done, this: .undefined, args: [ctx.bool(completed)])
                    if r.isException || ctx.hasException { ctx.release(ctx.takeException()) } else { ctx.release(r) }
                    ctx.release(done)
                    finish()
                }) else { return }
                wake()
            }
            return c.bool(true)
        }
        #endif
        #if canImport(AVFoundation) && !os(watchOS)
        ctx.defineMethod(on: native, name: "speechVoices", length: 0) { c, _, _ in c.string(JustPageSpeech.voicesJSON) }
        ctx.defineMethod(on: native, name: "speechCallback", length: 1) { [weak self] c, _, args in
            guard let self else { return c.undefined }
            JustPageSpeech.shared.register(holder: holder, callback: c.retain(args[0]), context: c, port: port,
                                           wake: { [weak self] in self?.wakeSoon() }, finish: { [weak self] in self?.finishHostTask() })
            return c.undefined
        }
        ctx.defineMethod(on: native, name: "speak", length: 7) { c, _, args in
            let id = Int(c.toDouble(args[0]) ?? 0)
            let text = c.string(of: args[1]) ?? "", lang = c.string(of: args[2]) ?? "", voice = c.string(of: args[3]) ?? ""
            let rate = c.toDouble(args[4]) ?? 1, pitch = c.toDouble(args[5]) ?? 1, volume = c.toDouble(args[6]) ?? 1
            JustPageSpeech.shared.speak(holder: holder, id: id, text: text, lang: lang, voiceURI: voice, rate: rate, pitch: pitch, volume: volume)
            return c.bool(true)
        }
        ctx.defineMethod(on: native, name: "speechControl", length: 1) { c, _, args in
            JustPageSpeech.shared.control(holder: holder, c.string(of: args[0]) ?? "")
            return c.undefined
        }
        #endif
        let skip = ctx.eval(source: JustPageWebAPIs.skip, filename: "<just-page-web-apis-skip>")
        let v = ctx.call(installer, this: .undefined, args: [native, skip])
        ctx.release(skip)
        ctx.release(native)
        ctx.release(installer)
        if v.isException || ctx.hasException {
            let e = ctx.takeException()
            let text = "[JustWebAPIs] install threw: " + describe(e)
            ctx.release(e)
            return ("warn", text)
        }
        let names = ctx.string(of: v) ?? ""
        ctx.release(v)
        return JustPageWebAPIs.debug ? ("info", "[JustWebAPIs] installed: " + names) : nil
    }

    /// Page close: a wake lock the page still held ends with it.
    func closePageWebAPIs() {
        JustPageWebAPIs.setWakeLock(false, holder: ObjectIdentifier(self))
        #if canImport(AVFoundation) && !os(watchOS)
        JustPageSpeech.shared.close(holder: ObjectIdentifier(self))
        #endif
    }
}

#if canImport(AVFoundation) && !os(watchOS)
/// The system synthesizer behind every Just page's `speechSynthesis` (one process-wide AVSpeechSynthesizer, used on
/// main). Each page registers a callback; synthesizer events for its utterances are posted to the page's thread as
/// `callback(id, type, charIndex, charLength)` (type start / boundary / pause / resume / end / cancel).
nonisolated final class JustPageSpeech: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    static let shared = JustPageSpeech()

    /// WebKit's `getVoices()` rows (the browser app `ScriptEngine.speechVoicesJSON`: every voice local and default).
    static let voicesJSON: String = {
        let voices = AVSpeechSynthesisVoice.speechVoices().map { v -> [Any] in [v.identifier, v.name, v.language, true, true] }
        if let data = try? JSONSerialization.data(withJSONObject: voices), let s = String(data: data, encoding: .utf8) { return s }
        return "[]"
    }()

    private struct Page {
        nonisolated(unsafe) var callback: JustValue
        weak var context: JustContext?
        let port: JustTaskPort
        let wake: @Sendable () -> Void
        let finish: @Sendable () -> Void
    }
    private let lock = NSLock()
    private var pages: [ObjectIdentifier: Page] = [:]
    private var utterances: [ObjectIdentifier: (holder: ObjectIdentifier, id: Int)] = [:]
    private var synthesizer: AVSpeechSynthesizer?

    func register(holder: ObjectIdentifier, callback: JustValue, context: JustContext, port: JustTaskPort,
                  wake: @escaping @Sendable () -> Void, finish: @escaping @Sendable () -> Void) {
        lock.lock()
        let old = pages[holder]
        pages[holder] = Page(callback: callback, context: context, port: port, wake: wake, finish: finish)
        lock.unlock()
        if let old, let c = old.context { c.release(old.callback) }
    }

    /// Page thread, before the runtime tears down: stops its speech and drops its callback.
    func close(holder: ObjectIdentifier) {
        lock.lock()
        let page = pages.removeValue(forKey: holder)
        let mine = utterances.filter { $0.value.holder == holder }
        for k in mine.keys { utterances.removeValue(forKey: k) }
        lock.unlock()
        if let page, let c = page.context { c.release(page.callback) }
        if !mine.isEmpty { DispatchQueue.main.async { self.synthesizer?.stopSpeaking(at: .immediate) } }
    }

    func speak(holder: ObjectIdentifier, id: Int, text: String, lang: String, voiceURI: String, rate: Double, pitch: Double, volume: Double) {
        if JustPageWebAPIs.debug { print("[JustWebAPIs] speak #\(id) \(text.count) characters lang=\(lang) voice=\(voiceURI)") }
        DispatchQueue.main.async {
            let u = AVSpeechUtterance(string: text)
            if !voiceURI.isEmpty, let v = AVSpeechSynthesisVoice(identifier: voiceURI) { u.voice = v }
            else if !lang.isEmpty, let v = AVSpeechSynthesisVoice(language: lang) { u.voice = v }
            // WebKit (PlatformSpeechSynthesizerCocoa): rate scales the default rate, pitch is the multiplier.
            let r = Float(rate) * AVSpeechUtteranceDefaultSpeechRate
            u.rate = min(max(r, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
            u.pitchMultiplier = Float(min(max(pitch, 0.5), 2))
            u.volume = Float(min(max(volume, 0), 1))
            self.lock.lock()
            self.utterances[ObjectIdentifier(u)] = (holder, id)
            self.lock.unlock()
            let s = self.synthesizer ?? AVSpeechSynthesizer()
            if self.synthesizer == nil { s.delegate = self; self.synthesizer = s }
            s.speak(u)
        }
    }

    func control(holder: ObjectIdentifier, _ op: String) {
        DispatchQueue.main.async {
            guard let s = self.synthesizer else { return }
            switch op {
            case "cancel": s.stopSpeaking(at: .immediate)
            case "pause": s.pauseSpeaking(at: .immediate)
            case "resume": s.continueSpeaking()
            default: break
            }
        }
    }

    private func deliver(_ u: AVSpeechUtterance, _ type: String, _ range: NSRange = NSRange(location: 0, length: 0), done: Bool = false) {
        lock.lock()
        let key = ObjectIdentifier(u)
        guard let entry = utterances[key], let page = pages[entry.holder] else { lock.unlock(); return }
        if done { utterances.removeValue(forKey: key) }
        lock.unlock()
        let id = entry.id
        nonisolated(unsafe) let callback = page.callback
        weak let weakContext = page.context
        let finish = page.finish
        guard page.port.post({ _ in
            guard let c = weakContext else { return }
            let r = c.call(callback, this: .undefined, args: [c.number(id), c.string(type), c.number(range.location), c.number(range.length)])
            if r.isException || c.hasException { c.release(c.takeException()) } else { c.release(r) }
            finish()
        }) else { return }
        page.wake()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) { deliver(utterance, "start") }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { deliver(utterance, "end", done: true) }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { deliver(utterance, "cancel", done: true) }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) { deliver(utterance, "pause") }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) { deliver(utterance, "resume") }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        deliver(utterance, "boundary", characterRange)
    }
}
#endif
