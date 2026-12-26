// JustPageCompat.swift
// Safari surface gaps on Just pages (a browser app real-site pass).
//
// Real sites loaded in a browser app threw on names WebKit has and Just does not yet: a media site's bundle on
// `HTMLObjectElement`, a docs generator on `SVGAnimatedString`, an analytics script (a news site and other news sites)
// on `navigator.plugins`, a survey script on `document.styleSheets`, a news site video player on `video.textTracks`.
// One ReferenceError ends the whole bundle, so the page never hydrates. the browser app answered each of these from its
// JeffJS polyfills; this is the same code, adapted to Just and limited to what Just lacks (every block checks first, so
// it turns itself off as Just grows the native version):
//   - interface objects by namespace + tag (`ctor(name, test)`, ScriptEngine.swift "13. SVG DOM": `instanceof`
//     answers from the element's namespace and tag; the prototype chains to the native SVGElement / HTMLElement),
//     for the HTML and SVG element interfaces, `HTMLDocument`, the `CSSRule` subclasses (by `rule.type`) and the
//     SVG value types (never an instance: Just's `className` is a string, so `instanceof SVGAnimatedString` is false
//     and libraries take their string path);
//   - `navigator.plugins` / `mimeTypes` / `pdfViewerEnabled` (the five PDF viewer plugins WebKit reports);
//   - `document.styleSheets` / `ShadowRoot.styleSheets` (a StyleSheetList of the `<style>` / `<link>` sheets in
//     tree order), `isSecureContext`, `crossOriginIsolated`;
//   - `FileReader` (functional, over `Blob.arrayBuffer`), `XMLSerializer`, `Option`;
//   - the missing Event subclasses (PopStateEvent, HashChangeEvent …: constructible, init members);
//   - `HTMLMediaElement.textTracks` (an empty TextTrackList, as the browser app's media polyfill) and `addTextTrack`.
//   It runs once per page realm before any page script (`JustPageHost.boot`). Not for engine gaps that a shim cannot
//   fix (named element globals, the RegExp size limit): those are listed in the HydraDOM neuron. Switches:
//   `HYDRADOM_JUST_PAGE_COMPAT_LEGACY=1` = not installed (the old behaviour); `HYDRADOM_JUST_PAGE_COMPAT_DEBUG=1` prints
//   `[JustCompat] installed: …` (what each page got) to the page console.

import Foundation
import Just

nonisolated enum JustPageCompat {
    static let legacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_PAGE_COMPAT_LEGACY"] == "1"
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_PAGE_COMPAT_DEBUG"] == "1"
    /// `HYDRADOM_JUST_PAGE_COMPAT_SKIP=plugins,styleSheets,…` leaves those blocks out (bisecting a page): interfaces,
    /// cssRules, plugins, secure, styleSheets, events, fileReader, xmlSerializer, option, textTracks.
    static let skip: String = {
        let raw = ProcessInfo.processInfo.environment["HYDRADOM_JUST_PAGE_COMPAT_SKIP"] ?? ""
        let names = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.allSatisfy { $0.isLetter } }
        return "[" + names.map { "'\($0)'" }.joined(separator: ",") + "]"
    }()

    /// Returns the names it added, space separated (for the debug print).
    static let source = #"""
(function(skipList) {
  'use strict';
  var g = globalThis, added = [];
  function on(block) { return skipList.indexOf(block) < 0; }
  var SVGNS = 'http://www.w3.org/2000/svg', HTMLNS = 'http://www.w3.org/1999/xhtml';
  function has(name) { try { return typeof g[name] !== 'undefined'; } catch (e) { return true; } }
  function def(o, k, v) { try { Object.defineProperty(o, k, { value: v, writable: true, enumerable: false, configurable: true }); return true; } catch (e) { return false; } }
  function getter(o, k, f) { try { Object.defineProperty(o, k, { get: f, enumerable: true, configurable: true }); return true; } catch (e) { return false; } }
  function isEl(o) { try { return !!o && typeof o === 'object' && o.nodeType === 1; } catch (e) { return false; } }
  function ns(o) { try { return o.namespaceURI; } catch (e) { return null; } }
  function tag(o) { try { return String(o.localName || '').toLowerCase(); } catch (e) { return ''; } }
  function isSVG(o) { return isEl(o) && ns(o) === SVGNS; }
  function isHTML(o) { return isEl(o) && (ns(o) === HTMLNS || !ns(o)); }

  // Interface objects by namespace + tag (the browser app ScriptEngine "13. SVG DOM" `ctor`).
  function ctor(name, parent, test) {
    if (has(name)) return;
    var C = function() { throw new TypeError('Illegal constructor'); };
    def(C, 'name', name);
    var pp = parent && parent.prototype ? parent.prototype : Object.prototype;
    var proto = Object.create(pp);
    def(proto, 'constructor', C);
    try { Object.defineProperty(proto, Symbol.toStringTag, { value: name, configurable: true }); } catch (e) {}
    def(C, 'prototype', proto);
    try { Object.setPrototypeOf(C, parent || Function.prototype); } catch (e) {}
    try { Object.defineProperty(C, Symbol.hasInstance, { value: function(o) { return test(o); }, configurable: true }); } catch (e) {}
    def(g, name, C);
    added.push(name);
  }
  function tags(pred, list) { var set = {}; list.split(' ').forEach(function(t) { set[t] = 1; }); return function(o) { return pred(o) && set[tag(o)] === 1; }; }
  function never() { return false; }

  var HE = g.HTMLElement, SE = g.SVGElement;
  if (HE && on('interfaces')) {
    [['HTMLObjectElement', 'object'], ['HTMLEmbedElement', 'embed'], ['HTMLMeterElement', 'meter'],
     ['HTMLProgressElement', 'progress'], ['HTMLOutputElement', 'output'], ['HTMLTrackElement', 'track'],
     ['HTMLDataListElement', 'datalist'], ['HTMLMapElement', 'map'], ['HTMLMenuElement', 'menu'],
     ['HTMLParamElement', 'param'], ['HTMLFrameElement', 'frame'], ['HTMLFrameSetElement', 'frameset'],
     ['HTMLMarqueeElement', 'marquee'], ['HTMLFontElement', 'font'], ['HTMLDirectoryElement', 'dir']
    ].forEach(function(p) { ctor(p[0], HE, tags(isHTML, p[1])); });
  }
  if (SE && on('interfaces')) {
    var GEOM = 'path rect circle ellipse line polyline polygon';
    var GRAPHICS = GEOM + ' svg g text tspan textPath use image foreignObject a switch'.toLowerCase();
    var TEXTC = 'text tspan textpath';
    ctor('SVGGraphicsElement', SE, tags(isSVG, GRAPHICS));
    ctor('SVGGeometryElement', g.SVGGraphicsElement, tags(isSVG, GEOM));
    ctor('SVGTextContentElement', g.SVGGraphicsElement, tags(isSVG, TEXTC));
    ctor('SVGTextPositioningElement', g.SVGTextContentElement, tags(isSVG, 'text tspan'));
    ctor('SVGGradientElement', SE, tags(isSVG, 'lineargradient radialgradient'));
    ctor('SVGAnimationElement', SE, tags(isSVG, 'animate animatetransform animatemotion set'));
    var GR = g.SVGGraphicsElement, GE = g.SVGGeometryElement, GD = g.SVGGradientElement, AN = g.SVGAnimationElement;
    [['SVGSVGElement', GR, 'svg'], ['SVGGElement', GR, 'g'], ['SVGDefsElement', GR, 'defs'], ['SVGUseElement', GR, 'use'],
     ['SVGImageElement', GR, 'image'], ['SVGSwitchElement', GR, 'switch'], ['SVGForeignObjectElement', GR, 'foreignobject'],
     ['SVGAElement', GR, 'a'], ['SVGPathElement', GE, 'path'], ['SVGRectElement', GE, 'rect'], ['SVGCircleElement', GE, 'circle'],
     ['SVGEllipseElement', GE, 'ellipse'], ['SVGLineElement', GE, 'line'], ['SVGPolylineElement', GE, 'polyline'],
     ['SVGPolygonElement', GE, 'polygon'], ['SVGTextElement', g.SVGTextPositioningElement, 'text'],
     ['SVGTSpanElement', g.SVGTextPositioningElement, 'tspan'], ['SVGTextPathElement', g.SVGTextContentElement, 'textpath'],
     ['SVGLinearGradientElement', GD, 'lineargradient'], ['SVGRadialGradientElement', GD, 'radialgradient'],
     ['SVGStopElement', SE, 'stop'], ['SVGClipPathElement', SE, 'clippath'], ['SVGMaskElement', SE, 'mask'],
     ['SVGPatternElement', SE, 'pattern'], ['SVGMarkerElement', SE, 'marker'], ['SVGSymbolElement', SE, 'symbol'],
     ['SVGStyleElement', SE, 'style'], ['SVGTitleElement', SE, 'title'], ['SVGDescElement', SE, 'desc'],
     ['SVGMetadataElement', SE, 'metadata'], ['SVGFilterElement', SE, 'filter'], ['SVGViewElement', SE, 'view'],
     ['SVGAnimateElement', AN, 'animate'], ['SVGAnimateTransformElement', AN, 'animatetransform'],
     ['SVGAnimateMotionElement', AN, 'animatemotion'], ['SVGSetElement', AN, 'set'], ['SVGMPathElement', SE, 'mpath'],
     ['SVGFEGaussianBlurElement', SE, 'fegaussianblur'], ['SVGFEColorMatrixElement', SE, 'fecolormatrix'],
     ['SVGFEOffsetElement', SE, 'feoffset'], ['SVGFEBlendElement', SE, 'feblend'], ['SVGFEFloodElement', SE, 'feflood'],
     ['SVGFECompositeElement', SE, 'fecomposite'], ['SVGFEMergeElement', SE, 'femerge'],
     ['SVGFEMergeNodeElement', SE, 'femergenode'], ['SVGFEDropShadowElement', SE, 'fedropshadow'],
     ['SVGFETurbulenceElement', SE, 'feturbulence'], ['SVGFEDisplacementMapElement', SE, 'fedisplacementmap'],
     ['SVGFEImageElement', SE, 'feimage'], ['SVGFEMorphologyElement', SE, 'femorphology'],
     ['SVGFEComponentTransferElement', SE, 'fecomponenttransfer']
    ].forEach(function(p) { ctor(p[0], p[1], tags(isSVG, p[2])); });
  }
  // SVG value types: Just answers these members with plain strings / numbers, so nothing is an instance.
  'SVGAnimatedString SVGAnimatedLength SVGAnimatedLengthList SVGAnimatedNumber SVGAnimatedNumberList SVGAnimatedInteger SVGAnimatedBoolean SVGAnimatedEnumeration SVGAnimatedAngle SVGAnimatedRect SVGAnimatedPreserveAspectRatio SVGAnimatedTransformList SVGLength SVGLengthList SVGNumber SVGNumberList SVGAngle SVGTransform SVGTransformList SVGMatrix SVGPoint SVGPointList SVGStringList SVGPreserveAspectRatio SVGUnitTypes'
    .split(' ').forEach(function(n) { if (on('interfaces')) ctor(n, null, never); });
  if (g.Document && on('interfaces')) ctor('HTMLDocument', g.Document, function(o) { try { return o != null && o.nodeType === 9; } catch (e) { return false; } });

  // CSSRule subclasses by `rule.type` (Just hands out CSSRule objects).
  if (g.CSSRule && on('cssRules')) {
    var R = g.CSSRule;
    function ruleType(t) { return function(o) { try { return o instanceof R && o.type === t; } catch (e) { return false; } }; }
    ctor('CSSGroupingRule', R, function(o) { try { return o instanceof R && (o.type === 4 || o.type === 12 || o.type === 0 && 'cssRules' in o); } catch (e) { return false; } });
    ctor('CSSConditionRule', g.CSSGroupingRule, function(o) { try { return o instanceof R && (o.type === 4 || o.type === 12); } catch (e) { return false; } });
    ctor('CSSStyleRule', R, ruleType(1));
    ctor('CSSImportRule', R, ruleType(3));
    ctor('CSSMediaRule', g.CSSConditionRule, ruleType(4));
    ctor('CSSFontFaceRule', R, ruleType(5));
    ctor('CSSPageRule', R, ruleType(6));
    ctor('CSSKeyframesRule', R, ruleType(7));
    ctor('CSSKeyframeRule', R, ruleType(8));
    ctor('CSSNamespaceRule', R, ruleType(10));
    ctor('CSSSupportsRule', g.CSSConditionRule, ruleType(12));
  }

  // navigator.plugins / mimeTypes (the browser app ScriptEngine device script: HTML §8.9.1.6, the five PDF viewer
  // plugins WebKit reports; detection libraries iterate them).
  var NP = g.Navigator && g.Navigator.prototype;
  if (NP && on('plugins') && typeof navigator.plugins === 'undefined') {
    var iter = Symbol.iterator, tagKey = Symbol.toStringTag;
    function iface(t, byKey) {
      var proto = {
        item: function item(i) { return this[i >>> 0] || null; },
        namedItem: function namedItem(n) { for (var j = 0; j < this.length; j++) { if (this[j][byKey] === n) return this[j]; } return null; }
      };
      proto[iter] = Array.prototype.values;
      Object.defineProperty(proto, tagKey, { value: t, configurable: true });
      return proto;
    }
    var pluginProto = iface('Plugin', 'type'), mimeProto = iface('MimeType', 'none');
    var pluginArrProto = iface('PluginArray', 'name'), mimeArrProto = iface('MimeTypeArray', 'type');
    pluginArrProto.refresh = function refresh() {};
    delete mimeProto.item; delete mimeProto.namedItem; delete mimeProto[iter];
    var names = ['PDF Viewer', 'Chrome PDF Viewer', 'Chromium PDF Viewer', 'Microsoft Edge PDF Viewer', 'WebKit built-in PDF'];
    var types = ['application/pdf', 'text/pdf'];
    var pluginArr = Object.create(pluginArrProto), mimeArr = Object.create(mimeArrProto);
    names.forEach(function(name, i) {
      var p = Object.create(pluginProto);
      p.name = name; p.description = 'Portable Document Format'; p.filename = 'internal-pdf-viewer';
      Object.defineProperty(p, 'length', { value: 2 });
      pluginArr[i] = p;
    });
    Object.defineProperty(pluginArr, 'length', { value: names.length });
    types.forEach(function(t, i) {
      var m = Object.create(mimeProto);
      m.type = t; m.suffixes = 'pdf'; m.description = 'Portable Document Format'; m.enabledPlugin = pluginArr[0];
      mimeArr[i] = m;
      for (var j = 0; j < names.length; j++) pluginArr[j][i] = m;
    });
    Object.defineProperty(mimeArr, 'length', { value: types.length });
    function named(o, k, v) { try { Object.defineProperty(o, k, { value: v, writable: false, enumerable: false, configurable: true }); } catch (e) {} }
    for (var n = 0; n < names.length; n++) {
      named(pluginArr, names[n], pluginArr[n]);
      for (var t = 0; t < types.length; t++) named(pluginArr[n], types[t], mimeArr[t]);
    }
    for (var m2 = 0; m2 < types.length; m2++) named(mimeArr, types[m2], mimeArr[m2]);
    getter(NP, 'plugins', function() { return pluginArr; });
    getter(NP, 'mimeTypes', function() { return mimeArr; });
    if (!('pdfViewerEnabled' in navigator)) getter(NP, 'pdfViewerEnabled', function() { return true; });
    ctor('PluginArray', null, function(o) { return o === pluginArr; });
    ctor('MimeTypeArray', null, function(o) { return o === mimeArr; });
    ctor('Plugin', null, function(o) { return o != null && Object.getPrototypeOf(o) === pluginProto; });
    ctor('MimeType', null, function(o) { return o != null && Object.getPrototypeOf(o) === mimeProto; });
    added.push('navigator.plugins');
  }

  // window.isSecureContext / crossOriginIsolated (HTML §8.1.3.4: https, localhost, file).
  if (on('secure') && !('isSecureContext' in g)) {
    var secure = (function() { try { var p = location.protocol, h = location.hostname;
      return p === 'https:' || p === 'file:' || p === 'wss:' || h === 'localhost' || h === '127.0.0.1' || h === '[::1]' || /\.localhost$/.test(h); } catch (e) { return false; } })();
    getter(g, 'isSecureContext', function() { return secure; });
    added.push('isSecureContext');
  }
  if (on('secure') && !('crossOriginIsolated' in g)) { getter(g, 'crossOriginIsolated', function() { return false; }); added.push('crossOriginIsolated'); }

  // document.styleSheets / ShadowRoot.styleSheets: the sheets of <style> and <link rel=stylesheet> in tree order.
  function sheetList(root) {
    var out = [];
    try {
      var els = root.querySelectorAll('style, link');
      for (var i = 0; i < els.length; i++) { var s = null; try { s = els[i].sheet; } catch (e) {} if (s) out.push(s); }
    } catch (e) {}
    var list = Object.create(g.StyleSheetList.prototype);
    for (var j = 0; j < out.length; j++) list[j] = out[j];
    Object.defineProperty(list, 'length', { value: out.length });
    return list;
  }
  if (g.Document && on('styleSheets') && !('styleSheets' in document)) {
    var SL = function StyleSheetList() { throw new TypeError('Illegal constructor'); };
    SL.prototype = { item: function item(i) { return this[i >>> 0] || null; } };
    SL.prototype[Symbol.iterator] = Array.prototype.values;
    Object.defineProperty(SL.prototype, Symbol.toStringTag, { value: 'StyleSheetList', configurable: true });
    def(SL.prototype, 'constructor', SL);
    if (!has('StyleSheetList')) { def(g, 'StyleSheetList', SL); added.push('StyleSheetList'); }
    getter(g.Document.prototype, 'styleSheets', function() { return sheetList(this); });
    if (g.ShadowRoot && !('styleSheets' in g.ShadowRoot.prototype)) getter(g.ShadowRoot.prototype, 'styleSheets', function() { return sheetList(this); });
    added.push('document.styleSheets');
  }

  // Event subclasses (the browser app makeEventCtor list): constructible, with their init members.
  function eventCtor(name, defaults, base) {
    if (!on('events') || has(name) || typeof g.Event !== 'function') return;
    var B = base || g.Event;
    var keys = Object.keys(defaults);
    var C = class extends B {
      constructor(type, init) {
        super(type, init);
        for (var i = 0; i < keys.length; i++) {
          var k = keys[i], v = init && init[k] !== undefined ? init[k] : defaults[k];
          try { Object.defineProperty(this, k, { value: v, enumerable: true, configurable: true }); } catch (e) {}
        }
      }
    };
    def(C, 'name', name);
    try { Object.defineProperty(C.prototype, Symbol.toStringTag, { value: name, configurable: true }); } catch (e) {}
    def(g, name, C);
    added.push(name);
  }
  eventCtor('PopStateEvent', { state: null });
  eventCtor('HashChangeEvent', { oldURL: '', newURL: '' });
  eventCtor('ClipboardEvent', { clipboardData: null });
  eventCtor('DragEvent', { dataTransfer: null }, g.MouseEvent);
  eventCtor('TrackEvent', { track: null });
  eventCtor('SecurityPolicyViolationEvent', { documentURI: '', referrer: '', blockedURI: '', violatedDirective: '',
    effectiveDirective: '', originalPolicy: '', sourceFile: '', sample: '', disposition: 'enforce', statusCode: 0, lineNumber: 0, columnNumber: 0 });
  eventCtor('DeviceMotionEvent', { acceleration: null, accelerationIncludingGravity: null, rotationRate: null, interval: 0 });
  eventCtor('DeviceOrientationEvent', { alpha: null, beta: null, gamma: null, absolute: false });
  eventCtor('ToggleEvent', { oldState: '', newState: '' });

  // FileReader (the browser app ScriptEngine "FileReader (FUNCTIONAL)", as an EventTarget with ProgressEvents).
  if (on('fileReader') && !has('FileReader') && typeof g.EventTarget === 'function') {
    var b64chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    function base64(bytes) {
      var out = '';
      for (var i = 0; i < bytes.length; i += 3) {
        var b0 = bytes[i], b1 = i + 1 < bytes.length ? bytes[i + 1] : 0, b2 = i + 2 < bytes.length ? bytes[i + 2] : 0;
        out += b64chars[b0 >> 2] + b64chars[((b0 & 3) << 4) | (b1 >> 4)]
          + (i + 1 < bytes.length ? b64chars[((b1 & 15) << 2) | (b2 >> 6)] : '=')
          + (i + 2 < bytes.length ? b64chars[b2 & 63] : '=');
      }
      return out;
    }
    var FR = class FileReader extends g.EventTarget {
      constructor() {
        super();
        this.readyState = 0; this.result = null; this.error = null;
        this.onload = null; this.onerror = null; this.onloadstart = null; this.onloadend = null; this.onprogress = null; this.onabort = null;
        this._token = 0;
      }
      _fire(type, total) {
        var e;
        try { e = new ProgressEvent(type, { lengthComputable: total != null, loaded: total || 0, total: total || 0 }); } catch (x) { e = new Event(type); }
        var h = this['on' + type];
        if (typeof h === 'function') { try { h.call(this, e); } catch (x) { setTimeout(function() { throw x; }, 0); } }
        this.dispatchEvent(e);
      }
      _read(blob, convert) {
        if (this.readyState === 1) throw new DOMException('The object is in an invalid state.', 'InvalidStateError');
        if (!blob || typeof blob.arrayBuffer !== 'function') throw new TypeError("Argument 1 ('blob') to FileReader.read must be an instance of Blob");
        var self = this, token = ++this._token;
        this.readyState = 1; this.result = null; this.error = null;
        queueMicrotask(function() {
          if (token !== self._token) return;
          self._fire('loadstart');
          blob.arrayBuffer().then(function(buf) {
            if (token !== self._token) return;
            self.result = convert(buf, blob); self.readyState = 2;
            self._fire('progress', buf.byteLength); self._fire('load', buf.byteLength); self._fire('loadend', buf.byteLength);
          }, function(err) {
            if (token !== self._token) return;
            self.error = err instanceof DOMException ? err : new DOMException(String(err && err.message || err), 'NotReadableError');
            self.readyState = 2; self._fire('error'); self._fire('loadend');
          });
        });
      }
      readAsArrayBuffer(blob) { this._read(blob, function(buf) { return buf; }); }
      readAsText(blob, encoding) {
        this._read(blob, function(buf) { try { return new TextDecoder(encoding || 'utf-8').decode(buf); } catch (e) { return new TextDecoder().decode(buf); } });
      }
      readAsDataURL(blob) {
        this._read(blob, function(buf, b) { return 'data:' + (b.type || 'application/octet-stream') + ';base64,' + base64(new Uint8Array(buf)); });
      }
      readAsBinaryString(blob) {
        this._read(blob, function(buf) { var a = new Uint8Array(buf), s = ''; for (var i = 0; i < a.length; i += 8192) s += String.fromCharCode.apply(null, a.subarray(i, i + 8192)); return s; });
      }
      abort() {
        if (this.readyState !== 1) return;
        this._token++; this.readyState = 2; this.result = null;
        this._fire('abort'); this._fire('loadend');
      }
    };
    FR.EMPTY = 0; FR.LOADING = 1; FR.DONE = 2;
    def(g, 'FileReader', FR);
    added.push('FileReader');
  }

  // XMLSerializer (the browser app ScriptEngine "XMLSerializer"): outerHTML for elements, the markup for others.
  if (on('xmlSerializer') && !has('XMLSerializer')) {
    var XS = function XMLSerializer() {};
    XS.prototype.serializeToString = function serializeToString(node) {
      if (node == null) throw new TypeError("Argument 1 ('root') to XMLSerializer.serializeToString must be an instance of Node");
      if (node.nodeType === 1) return node.outerHTML;
      if (node.nodeType === 9) { var d = node.documentElement; return d ? d.outerHTML : ''; }
      if (node.nodeType === 11) { var s = ''; for (var c = node.firstChild; c; c = c.nextSibling) s += serializeToString(c); return s; }
      if (node.nodeType === 3) { var t = document.createElement('div'); t.textContent = node.data; return t.innerHTML; }
      if (node.nodeType === 8) return '<!--' + node.data + '-->';
      return node.textContent || '';
    };
    def(g, 'XMLSerializer', XS);
    added.push('XMLSerializer');
  }

  // Option(text, value, defaultSelected, selected) (HTML §4.10.10).
  if (on('option') && !has('Option') && typeof g.HTMLOptionElement === 'function') {
    var Opt = function Option(text, value, defaultSelected, selected) {
      var o = document.createElement('option');
      if (text !== undefined) o.textContent = String(text);
      if (value !== undefined) o.setAttribute('value', String(value));
      if (defaultSelected) o.setAttribute('selected', '');
      if (selected !== undefined) o.selected = !!selected; else if (defaultSelected) o.selected = true;
      return o;
    };
    def(Opt, 'prototype', g.HTMLOptionElement.prototype);
    def(g, 'Option', Opt);
    added.push('Option');
  }

  // HTMLMediaElement.textTracks / addTextTrack (the browser app media polyfill: an empty list), TextTrack* interfaces.
  var MP = g.HTMLMediaElement && g.HTMLMediaElement.prototype;
  if (MP && on('textTracks') && !('textTracks' in MP) && typeof g.EventTarget === 'function') {
    var TTL = class TextTrackList extends g.EventTarget {
      constructor() { super(); this.onaddtrack = null; this.onremovetrack = null; this.onchange = null; Object.defineProperty(this, 'length', { value: 0, writable: true }); }
      getTrackById(id) { for (var i = 0; i < this.length; i++) if (this[i].id === id) return this[i]; return null; }
      [Symbol.iterator]() { return Array.prototype.values.call(this); }
    };
    var TT = class TextTrack extends g.EventTarget {
      constructor(kind, label, language) {
        super(); this.kind = kind || 'subtitles'; this.label = label || ''; this.language = language || ''; this.id = '';
        this.mode = 'hidden'; this.cues = []; this.activeCues = []; this.oncuechange = null; this.inBandMetadataTrackDispatchType = '';
      }
      addCue(c) { this.cues.push(c); }
      removeCue(c) { var i = this.cues.indexOf(c); if (i >= 0) this.cues.splice(i, 1); }
    };
    var lists = new WeakMap();
    getter(MP, 'textTracks', function() { var l = lists.get(this); if (!l) { l = new TTL(); lists.set(this, l); } return l; });
    def(MP, 'addTextTrack', function addTextTrack(kind, label, language) {
      var l = this.textTracks, t = new TT(kind, label, language);
      l[l.length] = t; l.length = l.length + 1;
      try { var e = new Event('addtrack'); e.track = t; l.dispatchEvent(e); } catch (x) {}
      return t;
    });
    if (!has('TextTrackList')) def(g, 'TextTrackList', TTL);
    if (!has('TextTrack')) def(g, 'TextTrack', TT);
    if (!has('TextTrackCue')) {
      var Cue = class TextTrackCue extends g.EventTarget {
        constructor(startTime, endTime, text) { super(); this.startTime = +startTime || 0; this.endTime = +endTime || 0; this.text = text == null ? '' : String(text); this.id = ''; this.track = null; this.pauseOnExit = false; }
      };
      def(g, 'TextTrackCue', Cue);
      if (!has('VTTCue')) def(g, 'VTTCue', class VTTCue extends Cue {});
    }
    if (!has('TextTrackCueList')) ctor('TextTrackCueList', null, never);
    added.push('textTracks');
  }

  return added.join(' ');
})
"""#
}

extension JustPageHost {
    /// Installs `JustPageCompat.source` in a page realm before its first script (end of boot step 5).
    /// Returns the console line to print (an install error, or the debug list), nil for none.
    func installPageCompat(_ ctx: JustContext) -> (level: String, text: String)? {
        guard !JustPageCompat.legacy else { return nil }
        let v = ctx.eval(source: "(" + JustPageCompat.source + ")(" + JustPageCompat.skip + ")", filename: "<just-page-compat>")
        if v.isException || ctx.hasException {
            let e = ctx.takeException()
            let text = "[JustCompat] install threw: " + describe(e)
            ctx.release(e)
            return ("warn", text)
        }
        let names = ctx.string(of: v) ?? ""
        ctx.release(v)
        return JustPageCompat.debug ? ("info", "[JustCompat] installed: " + names) : nil
    }
}
