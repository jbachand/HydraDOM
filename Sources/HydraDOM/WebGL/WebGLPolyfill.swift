// WebGLPolyfill.swift
//
// WebGL (2026-10-22): the JS half — WebGLRenderingContext / WebGL2RenderingContext (WebGL 1.0 §5,
// WebGL 2.0 §3), the WebGLObject wrappers, WebGLActiveInfo / WebGLShaderPrecisionFormat /
// WebGLUniformLocation, the extension objects and `HTMLCanvasElement.getContext('webgl' |
// 'experimental-webgl' | 'webgl2')` (through `window.__rnWebGLGetContext`, which the canvas
// polyfill calls). Every GL call is one `__rnGL(op, ctxId, …)` native call (`WebGLBridge`); a
// call that drew schedules one present at the end of the task.
//
// Part of `<poly:dynamic>` (no .jfbc regen for edits). `@OP(name)` is replaced by the op number
// (`WebGLOp`) once per process. Methods are defined on the interface prototypes before the Safari
// surface pass, so they print as native code and sit in WebKit's order.

import Foundation

nonisolated enum WebGLPolyfill {

    static let source: String = {
        var s = template
        for op in WebGLOp.allCases {
            s = s.replacingOccurrences(of: "@OP(\(op))", with: String(op.rawValue))
        }
        return s
    }()

    private static let template = #"""
(function () {
  'use strict';
  if (window.__rnWebGLGetContext) return;
  var N = window.__rnGL;
  if (typeof N !== 'function') return;
  var W1 = window.WebGLRenderingContext, W2 = window.WebGL2RenderingContext;
  if (typeof W1 !== 'function') return;
  var hasW2 = typeof W2 === 'function';

  function hid(o, k, v) {
    try { Object.defineProperty(o, k, { value: v, writable: true, configurable: true, enumerable: false }); } catch (e) { o[k] = v; }
    return v;
  }
  function proto(name) { var F = window[name]; return F && F.prototype ? F.prototype : Object.prototype; }
  var PB = proto('WebGLBuffer'), PT = proto('WebGLTexture'), PF = proto('WebGLFramebuffer'), PR = proto('WebGLRenderbuffer');
  var PP = proto('WebGLProgram'), PS = proto('WebGLShader'), PQ = proto('WebGLQuery'), PSa = proto('WebGLSampler');
  var PSy = proto('WebGLSync'), PTF = proto('WebGLTransformFeedback'), PV = proto('WebGLVertexArrayObject');
  var PU = proto('WebGLUniformLocation'), PA = proto('WebGLActiveInfo'), PSP = proto('WebGLShaderPrecisionFormat');

  // A wrapper for object `n` of context `c` (one per name).
  function wrap(c, p, n) {
    if (!n) return null;
    var t = c._o;
    var o = t[n];
    if (o) return o;
    o = Object.create(p);
    hid(o, '_n', n); hid(o, '_c', c); hid(o, '_d', false);
    t[n] = o;
    return o;
  }
  // The name of a wrapper argument: 0 for null, -1 (and INVALID_OPERATION) for a wrong / foreign object.
  function nm(c, o, p) {
    if (o === null || o === undefined) return 0;
    if (typeof o !== 'object' || Object.getPrototypeOf(o) !== p) throw new TypeError('Argument must be an instance of ' + (p.constructor && p.constructor.name || 'WebGLObject'));
    if (o._c !== c) { N(@OP(setError), c._i, 0x0502); return -1; }
    return o._n;
  }
  function info(name, size, type) {
    var o = Object.create(PA);
    hid(o, 'name', name); hid(o, 'size', size); hid(o, 'type', type);
    return o;
  }
  function f32(v, n) {
    if (v instanceof Float32Array) return v;
    if (v && typeof v.length === 'number') { var a = new Float32Array(v.length); for (var i = 0; i < v.length; i++) a[i] = +v[i]; return a; }
    throw new TypeError('Value is not a sequence');
  }
  function i32(v) {
    if (v instanceof Int32Array) return v;
    if (v && typeof v.length === 'number') { var a = new Int32Array(v.length); for (var i = 0; i < v.length; i++) a[i] = v[i] | 0; return a; }
    throw new TypeError('Value is not a sequence');
  }
  function u32(v) {
    if (v instanceof Uint32Array) return v;
    if (v && typeof v.length === 'number') { var a = new Uint32Array(v.length); for (var i = 0; i < v.length; i++) a[i] = v[i] >>> 0; return a; }
    throw new TypeError('Value is not a sequence');
  }
  function sub(a, off, len) {
    off = off >>> 0;
    if (len === undefined || len === 0) len = a.length - off; else len = len >>> 0;
    if (off === 0 && len === a.length) return a;
    if (off + len > a.length) return null;
    return a.subarray(off, off + len);
  }
  function isView(v) { return v && typeof v === 'object' && (ArrayBuffer.isView(v) || v instanceof ArrayBuffer); }
  function tagOf(el) { try { return el && el.tagName ? String(el.tagName).toLowerCase() : ''; } catch (e) { return ''; } }

  // Present once per task after drawing (the canvas shows the drawing buffer at the next rendering update).
  var dirty = [], scheduled = false;
  function presentAll() {
    scheduled = false;
    var list = dirty; dirty = [];
    for (var i = 0; i < list.length; i++) { list[i]._p = false; if (!list[i]._lost) N(@OP(present), list[i]._i); }
  }
  function drew(c) {
    if (c._p) return;
    c._p = true;
    dirty.push(c);
    if (!scheduled) {
      scheduled = true;
      var q = window.__rnQueueTask;
      if (typeof q === 'function') q(presentAll, 0); else setTimeout(presentAll, 0);
    }
  }

  var M = {};   // methods shared by WebGL 1 and 2
  var M2 = {};  // WebGL 2 only

  // ---- state ----
  M.activeTexture = function activeTexture(t) { N(@OP(activeTexture), this._i, t); };
  M.blendColor = function blendColor(r, g, b, a) { N(@OP(blendColor), this._i, +r, +g, +b, +a); };
  M.blendEquation = function blendEquation(m) { N(@OP(blendEquationSeparate), this._i, m, m); };
  M.blendEquationSeparate = function blendEquationSeparate(a, b) { N(@OP(blendEquationSeparate), this._i, a, b); };
  M.blendFunc = function blendFunc(s, d) { N(@OP(blendFuncSeparate), this._i, s, d, s, d); };
  M.blendFuncSeparate = function blendFuncSeparate(a, b, c, d) { N(@OP(blendFuncSeparate), this._i, a, b, c, d); };
  M.clearColor = function clearColor(r, g, b, a) { N(@OP(clearColor), this._i, +r, +g, +b, +a); };
  M.clearDepth = function clearDepth(d) { N(@OP(clearDepth), this._i, +d); };
  M.clearStencil = function clearStencil(s) { N(@OP(clearStencil), this._i, s); };
  M.colorMask = function colorMask(r, g, b, a) { N(@OP(colorMask), this._i, r ? 1 : 0, g ? 1 : 0, b ? 1 : 0, a ? 1 : 0); };
  M.cullFace = function cullFace(m) { N(@OP(cullFace), this._i, m); };
  M.depthFunc = function depthFunc(f) { N(@OP(depthFunc), this._i, f); };
  M.depthMask = function depthMask(f) { N(@OP(depthMask), this._i, f ? 1 : 0); };
  M.depthRange = function depthRange(n, f) { N(@OP(depthRange), this._i, +n, +f); };
  M.disable = function disable(c) { N(@OP(disable), this._i, c); };
  M.enable = function enable(c) { N(@OP(enable), this._i, c); };
  M.frontFace = function frontFace(m) { N(@OP(frontFace), this._i, m); };
  M.hint = function hint(t, m) { N(@OP(hint), this._i, t, m); };
  M.isEnabled = function isEnabled(c) { return !!N(@OP(isEnabled), this._i, c); };
  M.lineWidth = function lineWidth(w) { N(@OP(lineWidth), this._i, +w); };
  M.pixelStorei = function pixelStorei(p, v) { N(@OP(pixelStorei), this._i, p, typeof v === 'boolean' ? (v ? 1 : 0) : v); };
  M.polygonOffset = function polygonOffset(f, u) { N(@OP(polygonOffset), this._i, +f, +u); };
  M.sampleCoverage = function sampleCoverage(v, inv) { N(@OP(sampleCoverage), this._i, +v, inv ? 1 : 0); };
  M.scissor = function scissor(x, y, w, h) { N(@OP(scissor), this._i, x, y, w, h); };
  M.stencilFunc = function stencilFunc(f, r, m) { N(@OP(stencilFuncSeparate), this._i, 0x0408, f, r, m); };
  M.stencilFuncSeparate = function stencilFuncSeparate(face, f, r, m) { N(@OP(stencilFuncSeparate), this._i, face, f, r, m); };
  M.stencilMask = function stencilMask(m) { N(@OP(stencilMaskSeparate), this._i, 0x0408, m); };
  M.stencilMaskSeparate = function stencilMaskSeparate(face, m) { N(@OP(stencilMaskSeparate), this._i, face, m); };
  M.stencilOp = function stencilOp(a, b, c) { N(@OP(stencilOpSeparate), this._i, 0x0408, a, b, c); };
  M.stencilOpSeparate = function stencilOpSeparate(face, a, b, c) { N(@OP(stencilOpSeparate), this._i, face, a, b, c); };
  M.viewport = function viewport(x, y, w, h) { N(@OP(viewport), this._i, x, y, w, h); };
  M.getError = function getError() { return N(@OP(getError), this._i) | 0; };
  M.finish = function finish() { N(@OP(finish), this._i); };
  M.flush = function flush() { N(@OP(flush), this._i); };
  M.isContextLost = function isContextLost() { return !!this._lost; };
  M.getContextAttributes = function getContextAttributes() {
    if (this._lost) return null;
    var a = this._a;
    var r = { alpha: a.alpha, antialias: a.antialias, depth: a.depth, failIfMajorPerformanceCaveat: a.failIfMajorPerformanceCaveat,
              powerPreference: a.powerPreference, premultipliedAlpha: a.premultipliedAlpha, preserveDrawingBuffer: a.preserveDrawingBuffer,
              stencil: a.stencil };
    return r;
  };
  M.makeXRCompatible = function makeXRCompatible() { return Promise.resolve(); };

  // ---- buffers ----
  M.createBuffer = function createBuffer() { return wrap(this, PB, N(@OP(createBuffer), this._i)); };
  M.deleteBuffer = function deleteBuffer(b) { var n = nm(this, b, PB); if (n > 0) { b._d = true; N(@OP(deleteBuffer), this._i, n); } };
  M.isBuffer = function isBuffer(b) { var n = nm(this, b, PB); return n > 0 && !b._d && !!N(@OP(isBuffer), this._i, n); };
  M.bindBuffer = function bindBuffer(t, b) { var n = nm(this, b, PB); if (n >= 0) N(@OP(bindBuffer), this._i, t, n); };
  M.bufferData = function bufferData(t, d, usage, srcOffset, length) {
    if (typeof d === 'number') { N(@OP(bufferDataSize), this._i, t, d, usage); return; }
    if (d === null || d === undefined) { N(@OP(setError), this._i, 0x0501); return; }
    if (!isView(d)) throw new TypeError("Argument 2 ('data') to WebGLRenderingContext.bufferData must be an instance of ArrayBuffer");
    N(@OP(bufferData), this._i, t, d, usage, srcOffset || 0, length || 0);
  };
  M.bufferSubData = function bufferSubData(t, off, d, srcOffset, length) {
    if (!isView(d)) throw new TypeError("Argument 3 ('data') to WebGLRenderingContext.bufferSubData must be an instance of ArrayBufferView");
    N(@OP(bufferSubData), this._i, t, off, d, srcOffset || 0, length || 0);
  };
  M.getBufferParameter = function getBufferParameter(t, p) { return N(@OP(getBufferParameter), this._i, t, p); };

  // ---- shaders / programs ----
  M.createShader = function createShader(t) { return wrap(this, PS, N(@OP(createShader), this._i, t)); };
  M.deleteShader = function deleteShader(s) { var n = nm(this, s, PS); if (n > 0) { s._d = true; N(@OP(deleteShader), this._i, n); } };
  M.isShader = function isShader(s) { var n = nm(this, s, PS); return n > 0 && !!N(@OP(isShader), this._i, n); };
  M.shaderSource = function shaderSource(s, src) { var n = nm(this, s, PS); if (n > 0) N(@OP(shaderSource), this._i, n, String(src)); else if (n === 0) N(@OP(setError), this._i, 0x0501); };
  M.compileShader = function compileShader(s) { var n = nm(this, s, PS); if (n > 0) N(@OP(compileShader), this._i, n); };
  M.getShaderParameter = function getShaderParameter(s, p) {
    if (this._lost && p === 0x91B1 && this._x.khr_parallel_shader_compile) return true;
    var n = nm(this, s, PS);
    return n > 0 ? N(@OP(getShaderParameter), this._i, n, p) : null;
  };
  M.getShaderInfoLog = function getShaderInfoLog(s) { var n = nm(this, s, PS); return n > 0 ? N(@OP(getShaderInfoLog), this._i, n) : null; };
  M.getShaderSource = function getShaderSource(s) { var n = nm(this, s, PS); return n > 0 ? N(@OP(getShaderSource), this._i, n) : null; };
  M.getShaderPrecisionFormat = function getShaderPrecisionFormat(st, pt) {
    var r = N(@OP(getShaderPrecisionFormat), this._i, st, pt);
    if (!r) return null;
    var o = Object.create(PSP);
    hid(o, 'rangeMin', r[0]); hid(o, 'rangeMax', r[1]); hid(o, 'precision', r[2]);
    return o;
  };
  M.createProgram = function createProgram() { return wrap(this, PP, N(@OP(createProgram), this._i)); };
  M.deleteProgram = function deleteProgram(p) { var n = nm(this, p, PP); if (n > 0) { p._d = true; N(@OP(deleteProgram), this._i, n); } };
  M.isProgram = function isProgram(p) { var n = nm(this, p, PP); return n > 0 && !!N(@OP(isProgram), this._i, n); };
  M.attachShader = function attachShader(p, s) { var a = nm(this, p, PP), b = nm(this, s, PS); if (a > 0 && b > 0) N(@OP(attachShader), this._i, a, b); };
  M.detachShader = function detachShader(p, s) { var a = nm(this, p, PP), b = nm(this, s, PS); if (a > 0 && b > 0) N(@OP(detachShader), this._i, a, b); };
  M.getAttachedShaders = function getAttachedShaders(p) {
    var n = nm(this, p, PP); if (n <= 0) return null;
    var r = N(@OP(getAttachedShaders), this._i, n); if (!r) return null;
    var out = []; for (var i = 0; i < r.length; i++) out.push(this._o[r[i]]);
    return out;
  };
  M.linkProgram = function linkProgram(p) { var n = nm(this, p, PP); if (n > 0) N(@OP(linkProgram), this._i, n); };
  M.useProgram = function useProgram(p) { var n = nm(this, p, PP); if (n >= 0) N(@OP(useProgram), this._i, n); };
  M.validateProgram = function validateProgram(p) { var n = nm(this, p, PP); if (n > 0) N(@OP(validateProgram), this._i, n); };
  M.getProgramParameter = function getProgramParameter(p, pn) {
    if (this._lost && pn === 0x91B1 && this._x.khr_parallel_shader_compile) return true;
    var n = nm(this, p, PP);
    return n > 0 ? N(@OP(getProgramParameter), this._i, n, pn) : null;
  };
  M.getProgramInfoLog = function getProgramInfoLog(p) { var n = nm(this, p, PP); return n > 0 ? N(@OP(getProgramInfoLog), this._i, n) : null; };
  M.bindAttribLocation = function bindAttribLocation(p, i, name) { var n = nm(this, p, PP); if (n > 0) N(@OP(bindAttribLocation), this._i, n, i, String(name)); };
  M.getAttribLocation = function getAttribLocation(p, name) { var n = nm(this, p, PP); return n > 0 ? N(@OP(getAttribLocation), this._i, n, String(name)) : -1; };
  M.getActiveAttrib = function getActiveAttrib(p, i) {
    var n = nm(this, p, PP); if (n <= 0) return null;
    var r = N(@OP(getActiveAttrib), this._i, n, i);
    return r ? info(r[0], r[1], r[2]) : null;
  };
  M.getActiveUniform = function getActiveUniform(p, i) {
    var n = nm(this, p, PP); if (n <= 0) return null;
    var r = N(@OP(getActiveUniform), this._i, n, i);
    return r ? info(r[0], r[1], r[2]) : null;
  };
  M.getUniformLocation = function getUniformLocation(p, name) {
    var n = nm(this, p, PP); if (n <= 0) return null;
    var r = N(@OP(getUniformLocation), this._i, n, String(name));
    if (!r) return null;
    var o = Object.create(PU);
    hid(o, '_n', r[0]); hid(o, '_g', r[1]); hid(o, '_c', this); hid(o, '_p', p);
    return o;
  };
  M.getUniform = function getUniform(p, l) {
    var n = nm(this, p, PP); if (n <= 0) return null;
    if (!l || l._c !== this || l._p !== p) { N(@OP(setError), this._i, 0x0502); return null; }
    var r = N(@OP(getUniform), this._i, n, l._n, l._g);
    if (!r) return null;
    var t = r[0], v = r.slice(1);
    switch (t) {
      case 0x1406: case 0x1404: case 0x1405: return v[0];
      case 0x8B56: return !!v[0];
      case 0x8B57: case 0x8B58: case 0x8B59: return v.map(function (x) { return !!x; });
      case 0x8B53: case 0x8B54: case 0x8B55: return new Int32Array(v);
      case 0x8DC6: case 0x8DC7: case 0x8DC8: return new Uint32Array(v);
      default:
        if (t >= 0x8B5E && t <= 0x8B62 || t >= 0x8DC1 && t <= 0x8DD7 || t === 0x8D66) return v[0];
        return new Float32Array(v);
    }
  };
  function loc(c, l) {
    if (l === null || l === undefined) return null;
    if (typeof l !== 'object' || Object.getPrototypeOf(l) !== PU) throw new TypeError("Argument 1 ('location') must be an instance of WebGLUniformLocation");
    if (l._c !== c) { N(@OP(setError), c._i, 0x0502); return null; }
    return l;
  }
  function uf(c, l, n, data) { l = loc(c, l); if (!l) return; N(@OP(uniformf), c._i, l._n, l._g, n, data); }
  function ui(c, l, n, data) { l = loc(c, l); if (!l) return; N(@OP(uniformi), c._i, l._n, l._g, n, data); }
  function uu(c, l, n, data) { l = loc(c, l); if (!l) return; N(@OP(uniformui), c._i, l._n, l._g, n, data); }
  function um(c, l, cols, rows, tr, data) { l = loc(c, l); if (!l) return; N(@OP(uniformMatrix), c._i, l._n, l._g, cols, rows, tr ? 1 : 0, data); }
  var F1 = new Float32Array(1), F2 = new Float32Array(2), F3 = new Float32Array(3), F4 = new Float32Array(4);
  var I1 = new Int32Array(1), I2 = new Int32Array(2), I3 = new Int32Array(3), I4 = new Int32Array(4);
  var U1 = new Uint32Array(1), U2 = new Uint32Array(2), U3 = new Uint32Array(3), U4 = new Uint32Array(4);
  M.uniform1f = function uniform1f(l, x) { F1[0] = x; uf(this, l, 1, F1); };
  M.uniform2f = function uniform2f(l, x, y) { F2[0] = x; F2[1] = y; uf(this, l, 2, F2); };
  M.uniform3f = function uniform3f(l, x, y, z) { F3[0] = x; F3[1] = y; F3[2] = z; uf(this, l, 3, F3); };
  M.uniform4f = function uniform4f(l, x, y, z, w) { F4[0] = x; F4[1] = y; F4[2] = z; F4[3] = w; uf(this, l, 4, F4); };
  M.uniform1i = function uniform1i(l, x) { I1[0] = x; ui(this, l, 1, I1); };
  M.uniform2i = function uniform2i(l, x, y) { I2[0] = x; I2[1] = y; ui(this, l, 2, I2); };
  M.uniform3i = function uniform3i(l, x, y, z) { I3[0] = x; I3[1] = y; I3[2] = z; ui(this, l, 3, I3); };
  M.uniform4i = function uniform4i(l, x, y, z, w) { I4[0] = x; I4[1] = y; I4[2] = z; I4[3] = w; ui(this, l, 4, I4); };
  function fv(n) { return function (l, v, so, sl) { var a = f32(v); if (so !== undefined) { a = sub(a, so, sl); if (!a) { N(@OP(setError), this._i, 0x0501); return; } } uf(this, l, n, a); }; }
  function iv(n) { return function (l, v, so, sl) { var a = i32(v); if (so !== undefined) { a = sub(a, so, sl); if (!a) { N(@OP(setError), this._i, 0x0501); return; } } ui(this, l, n, a); }; }
  function uv(n) { return function (l, v, so, sl) { var a = u32(v); if (so !== undefined) { a = sub(a, so, sl); if (!a) { N(@OP(setError), this._i, 0x0501); return; } } uu(this, l, n, a); }; }
  function mv(c, r) { return function (l, tr, v, so, sl) { var a = f32(v); if (so !== undefined) { a = sub(a, so, sl); if (!a) { N(@OP(setError), this._i, 0x0501); return; } } um(this, l, c, r, tr, a); }; }
  function named(fn, name) { try { Object.defineProperty(fn, 'name', { value: name, configurable: true }); } catch (e) {} return fn; }
  M.uniform1fv = named(fv(1), 'uniform1fv'); M.uniform2fv = named(fv(2), 'uniform2fv'); M.uniform3fv = named(fv(3), 'uniform3fv'); M.uniform4fv = named(fv(4), 'uniform4fv');
  M.uniform1iv = named(iv(1), 'uniform1iv'); M.uniform2iv = named(iv(2), 'uniform2iv'); M.uniform3iv = named(iv(3), 'uniform3iv'); M.uniform4iv = named(iv(4), 'uniform4iv');
  M.uniformMatrix2fv = named(mv(2, 2), 'uniformMatrix2fv'); M.uniformMatrix3fv = named(mv(3, 3), 'uniformMatrix3fv'); M.uniformMatrix4fv = named(mv(4, 4), 'uniformMatrix4fv');
  M2.uniform1ui = function uniform1ui(l, x) { U1[0] = x; uu(this, l, 1, U1); };
  M2.uniform2ui = function uniform2ui(l, x, y) { U2[0] = x; U2[1] = y; uu(this, l, 2, U2); };
  M2.uniform3ui = function uniform3ui(l, x, y, z) { U3[0] = x; U3[1] = y; U3[2] = z; uu(this, l, 3, U3); };
  M2.uniform4ui = function uniform4ui(l, x, y, z, w) { U4[0] = x; U4[1] = y; U4[2] = z; U4[3] = w; uu(this, l, 4, U4); };
  M2.uniform1uiv = named(uv(1), 'uniform1uiv'); M2.uniform2uiv = named(uv(2), 'uniform2uiv'); M2.uniform3uiv = named(uv(3), 'uniform3uiv'); M2.uniform4uiv = named(uv(4), 'uniform4uiv');
  M2.uniformMatrix2x3fv = named(mv(2, 3), 'uniformMatrix2x3fv'); M2.uniformMatrix3x2fv = named(mv(3, 2), 'uniformMatrix3x2fv');
  M2.uniformMatrix2x4fv = named(mv(2, 4), 'uniformMatrix2x4fv'); M2.uniformMatrix4x2fv = named(mv(4, 2), 'uniformMatrix4x2fv');
  M2.uniformMatrix3x4fv = named(mv(3, 4), 'uniformMatrix3x4fv'); M2.uniformMatrix4x3fv = named(mv(4, 3), 'uniformMatrix4x3fv');

  // ---- vertex attributes ----
  M.enableVertexAttribArray = function enableVertexAttribArray(i) { N(@OP(enableVertexAttribArray), this._i, i); };
  M.disableVertexAttribArray = function disableVertexAttribArray(i) { N(@OP(disableVertexAttribArray), this._i, i); };
  M.vertexAttribPointer = function vertexAttribPointer(i, size, type, norm, stride, off) { N(@OP(vertexAttribPointer), this._i, i, size, type, norm ? 1 : 0, stride, off); };
  M.vertexAttrib1f = function vertexAttrib1f(i, x) { N(@OP(vertexAttrib), this._i, i, +x, 0, 0, 1); };
  M.vertexAttrib2f = function vertexAttrib2f(i, x, y) { N(@OP(vertexAttrib), this._i, i, +x, +y, 0, 1); };
  M.vertexAttrib3f = function vertexAttrib3f(i, x, y, z) { N(@OP(vertexAttrib), this._i, i, +x, +y, +z, 1); };
  M.vertexAttrib4f = function vertexAttrib4f(i, x, y, z, w) { N(@OP(vertexAttrib), this._i, i, +x, +y, +z, +w); };
  function va(n) {
    return function (i, v) {
      var a = f32(v);
      if (a.length < n) { N(@OP(setError), this._i, 0x0501); return; }
      N(@OP(vertexAttrib), this._i, i, a[0], n > 1 ? a[1] : 0, n > 2 ? a[2] : 0, n > 3 ? a[3] : 1);
    };
  }
  M.vertexAttrib1fv = named(va(1), 'vertexAttrib1fv'); M.vertexAttrib2fv = named(va(2), 'vertexAttrib2fv');
  M.vertexAttrib3fv = named(va(3), 'vertexAttrib3fv'); M.vertexAttrib4fv = named(va(4), 'vertexAttrib4fv');
  M.getVertexAttrib = function getVertexAttrib(i, p) {
    var r = N(@OP(getVertexAttrib), this._i, i, p);
    if (p === 0x889F) return r ? this._o[r] || null : null;
    if (r && typeof r === 'object' && r.length === 5 && typeof r[0] === 'string') {
      var v = r.slice(1);
      return r[0] === 'i32' ? new Int32Array(v) : r[0] === 'u32' ? new Uint32Array(v) : new Float32Array(v);
    }
    return r;
  };
  M.getVertexAttribOffset = function getVertexAttribOffset(i, p) { return N(@OP(getVertexAttribOffset), this._i, i, p); };
  M2.vertexAttribIPointer = function vertexAttribIPointer(i, size, type, stride, off) { N(@OP(vertexAttribIPointer), this._i, i, size, type, stride, off); };
  M2.vertexAttribI4i = function vertexAttribI4i(i, x, y, z, w) { N(@OP(vertexAttribI), this._i, i, x, y, z, w, 0); };
  M2.vertexAttribI4ui = function vertexAttribI4ui(i, x, y, z, w) { N(@OP(vertexAttribI), this._i, i, x, y, z, w, 1); };
  M2.vertexAttribI4iv = function vertexAttribI4iv(i, v) { var a = i32(v); N(@OP(vertexAttribI), this._i, i, a[0], a[1], a[2], a[3], 0); };
  M2.vertexAttribI4uiv = function vertexAttribI4uiv(i, v) { var a = u32(v); N(@OP(vertexAttribI), this._i, i, a[0], a[1], a[2], a[3], 1); };
  M2.vertexAttribDivisor = function vertexAttribDivisor(i, d) { N(@OP(vertexAttribDivisor), this._i, i, d); };

  // ---- drawing ----
  M.clear = function clear(m) { N(@OP(clear), this._i, m); drew(this); };
  M.drawArrays = function drawArrays(m, f, c) { N(@OP(drawArrays), this._i, m, f, c); drew(this); };
  M.drawElements = function drawElements(m, c, t, o) { N(@OP(drawElements), this._i, m, c, t, o); drew(this); };
  M2.drawArraysInstanced = function drawArraysInstanced(m, f, c, n) { N(@OP(drawArraysInstanced), this._i, m, f, c, n); drew(this); };
  M2.drawElementsInstanced = function drawElementsInstanced(m, c, t, o, n) { N(@OP(drawElementsInstanced), this._i, m, c, t, o, n); drew(this); };
  M2.drawRangeElements = function drawRangeElements(m, s, e, c, t, o) { N(@OP(drawRangeElements), this._i, m, s, e, c, t, o); drew(this); };
  M2.drawBuffers = function drawBuffers(list) {
    var a = [@OP(drawBuffers), this._i];
    for (var i = 0; i < list.length; i++) a.push(list[i]);
    N.apply(null, a);
  };
  M2.clearBufferfv = function clearBufferfv(b, d, v, so) { var a = f32(v); so = so >>> 0; N(@OP(clearBuffer), this._i, b, d, 0, a[so], a[so + 1], a[so + 2], a[so + 3]); drew(this); };
  M2.clearBufferiv = function clearBufferiv(b, d, v, so) { var a = i32(v); so = so >>> 0; N(@OP(clearBuffer), this._i, b, d, 1, a[so], a[so + 1], a[so + 2], a[so + 3]); drew(this); };
  M2.clearBufferuiv = function clearBufferuiv(b, d, v, so) { var a = u32(v); so = so >>> 0; N(@OP(clearBuffer), this._i, b, d, 2, a[so], a[so + 1], a[so + 2], a[so + 3]); drew(this); };
  M2.clearBufferfi = function clearBufferfi(b, d, depth, stencil) { N(@OP(clearBuffer), this._i, b, d, 3, +depth, stencil | 0); drew(this); };

  // ---- textures ----
  M.createTexture = function createTexture() { return wrap(this, PT, N(@OP(createTexture), this._i)); };
  M.deleteTexture = function deleteTexture(t) { var n = nm(this, t, PT); if (n > 0) { t._d = true; N(@OP(deleteTexture), this._i, n); } };
  M.isTexture = function isTexture(t) { var n = nm(this, t, PT); return n > 0 && !t._d && !!N(@OP(isTexture), this._i, n); };
  M.bindTexture = function bindTexture(tg, t) { var n = nm(this, t, PT); if (n >= 0) N(@OP(bindTexture), this._i, tg, n); };
  M.texParameterf = function texParameterf(t, p, v) { N(@OP(texParameterf), this._i, t, p, +v); };
  M.texParameteri = function texParameteri(t, p, v) { N(@OP(texParameteri), this._i, t, p, v); };
  M.getTexParameter = function getTexParameter(t, p) { return N(@OP(getTexParameter), this._i, t, p); };
  M.generateMipmap = function generateMipmap(t) { N(@OP(generateMipmap), this._i, t); };
  // An image-like source: an element, ImageData or ImageBitmap.
  function srcArgs(c, src) {
    if (src === null || src === undefined) return null;
    var t = tagOf(src);
    if (t === 'img' || t === 'canvas' || t === 'video' || t === 'image') {
      if (t === 'canvas' && src.__rnCtxKind === 'webgl' && src.__rnGLCtx) { var o = src.__rnGLCtx; if (o._p) { o._p = false; N(@OP(present), o._i); } }
      // A 2D canvas's drawing commands are batched per microtask: run them first.
      if (t === 'canvas' && src.__rnCtxKind !== 'webgl' && typeof window.__rnCanvasFlush === 'function') window.__rnCanvasFlush();
      return [src];
    }
    if (typeof ImageData === 'function' && src instanceof ImageData) return [src.data, src.width, src.height];
    if (src && src.__rnBitmapData) return [src.__rnBitmapData, src.width, src.height];
    if (typeof ImageBitmap === 'function' && src instanceof ImageBitmap && src.__rnSource) return srcArgs(c, src.__rnSource);
    throw new TypeError("Argument 6 ('source') to WebGLRenderingContext.texImage2D must be an instance of ImageBitmap, ImageData, HTMLImageElement, HTMLCanvasElement or HTMLVideoElement");
  }
  M.texImage2D = function texImage2D(t, l, ifmt) {
    var n = arguments.length;
    if (n === 6) {
      var s = srcArgs(this, arguments[5]);
      if (!s) { N(@OP(setError), this._i, 0x0501); return; }
      N.apply(null, [@OP(texImage2DSource), this._i, t, l, ifmt, arguments[3], arguments[4]].concat(s));
      return;
    }
    if (n < 9 && !(this._v === 2 && n >= 9)) {
      if (n < 9) throw new TypeError('Not enough arguments');
    }
    var w = arguments[3], h = arguments[4], b = arguments[5], f = arguments[6], ty = arguments[7], px = arguments[8];
    if (this._v === 2 && typeof px === 'number') { N(@OP(texImage2DPBO), this._i, t, l, ifmt, w, h, b, f, ty, px); return; }
    if (px !== null && px !== undefined && !ArrayBuffer.isView(px)) {
      var s2 = srcArgs(this, px);
      if (this._v === 2 && s2) { N.apply(null, [@OP(texImage2DSource), this._i, t, l, ifmt, f, ty].concat(s2)); return; }
      throw new TypeError("Argument 9 ('pixels') to WebGLRenderingContext.texImage2D must be an instance of ArrayBufferView");
    }
    N(@OP(texImage2D), this._i, t, l, ifmt, w, h, b, f, ty, px === undefined ? null : px, arguments[9] || 0);
  };
  M.texSubImage2D = function texSubImage2D(t, l, x, y) {
    var n = arguments.length;
    if (n === 7) {
      var s = srcArgs(this, arguments[6]);
      if (!s) { N(@OP(setError), this._i, 0x0501); return; }
      N.apply(null, [@OP(texSubImage2DSource), this._i, t, l, x, y, arguments[4], arguments[5]].concat(s));
      return;
    }
    var w = arguments[4], h = arguments[5], f = arguments[6], ty = arguments[7], px = arguments[8];
    if (this._v === 2 && typeof px === 'number') { N(@OP(texSubImage2DPBO), this._i, t, l, x, y, w, h, f, ty, px); return; }
    if (px !== null && px !== undefined && !ArrayBuffer.isView(px)) {
      var s2 = srcArgs(this, px);
      if (this._v === 2 && s2) { N.apply(null, [@OP(texSubImage2DSource), this._i, t, l, x, y, f, ty].concat(s2)); return; }
      throw new TypeError("Argument 9 ('pixels') to WebGLRenderingContext.texSubImage2D must be an instance of ArrayBufferView");
    }
    N(@OP(texSubImage2D), this._i, t, l, x, y, w, h, f, ty, px === undefined ? null : px, arguments[9] || 0);
  };
  M.copyTexImage2D = function copyTexImage2D(t, l, ifmt, x, y, w, h, b) { N(@OP(copyTexImage2D), this._i, t, l, ifmt, x, y, w, h, b); };
  M.copyTexSubImage2D = function copyTexSubImage2D(t, l, xo, yo, x, y, w, h) { N(@OP(copyTexSubImage2D), this._i, t, l, xo, yo, x, y, w, h); };
  M.compressedTexImage2D = function compressedTexImage2D(t, l, ifmt, w, h, b, d, so, sl) {
    if (typeof d === 'number') { N(@OP(setError), this._i, 0x0502); return; }
    if (so !== undefined) d = sub(d, so, sl);
    N(@OP(compressedTexImage2D), this._i, t, l, ifmt, w, h, b, d);
  };
  M.compressedTexSubImage2D = function compressedTexSubImage2D(t, l, x, y, w, h, f, d, so, sl) {
    if (typeof d === 'number') { N(@OP(setError), this._i, 0x0502); return; }
    if (so !== undefined) d = sub(d, so, sl);
    N(@OP(compressedTexSubImage2D), this._i, t, l, x, y, w, h, f, d);
  };
  M2.texStorage2D = function texStorage2D(t, lv, ifmt, w, h) { N(@OP(texStorage2D), this._i, t, lv, ifmt, w, h); };
  M2.texStorage3D = function texStorage3D(t, lv, ifmt, w, h, d) { N(@OP(texStorage3D), this._i, t, lv, ifmt, w, h, d); };
  M2.texImage3D = function texImage3D(t, l, ifmt, w, h, d, b, f, ty, px, so) {
    if (typeof px === 'number') { N(@OP(setError), this._i, 0x0502); return; }
    if (px !== null && px !== undefined && !ArrayBuffer.isView(px)) {
      var s = srcArgs(this, px);
      N.apply(null, [@OP(texImage3DSource), this._i, t, l, ifmt, w, h, d, b, f, ty].concat(s));
      return;
    }
    N(@OP(texImage3D), this._i, t, l, ifmt, w, h, d, b, f, ty, px === undefined ? null : px, so || 0);
  };
  M2.texSubImage3D = function texSubImage3D(t, l, x, y, z, w, h, d, f, ty, px, so) {
    if (typeof px === 'number') { N(@OP(setError), this._i, 0x0502); return; }
    if (px !== null && px !== undefined && !ArrayBuffer.isView(px)) {
      var s = srcArgs(this, px);
      N.apply(null, [@OP(texSubImage3DSource), this._i, t, l, x, y, z, w, h, d, f, ty].concat(s));
      return;
    }
    N(@OP(texSubImage3D), this._i, t, l, x, y, z, w, h, d, f, ty, px, so || 0);
  };
  M2.copyTexSubImage3D = function copyTexSubImage3D(t, l, xo, yo, zo, x, y, w, h) { N(@OP(copyTexSubImage3D), this._i, t, l, xo, yo, zo, x, y, w, h); };
  M2.compressedTexImage3D = function compressedTexImage3D() { N(@OP(compressedTexImage3D), this._i); };
  M2.compressedTexSubImage3D = function compressedTexSubImage3D() { N(@OP(compressedTexSubImage3D), this._i); };

  // ---- framebuffers / renderbuffers ----
  M.createFramebuffer = function createFramebuffer() { return wrap(this, PF, N(@OP(createFramebuffer), this._i)); };
  M.deleteFramebuffer = function deleteFramebuffer(f) { var n = nm(this, f, PF); if (n > 0) { f._d = true; N(@OP(deleteFramebuffer), this._i, n); } };
  M.isFramebuffer = function isFramebuffer(f) { var n = nm(this, f, PF); return n > 0 && !f._d && !!N(@OP(isFramebuffer), this._i, n); };
  M.bindFramebuffer = function bindFramebuffer(t, f) { var n = nm(this, f, PF); if (n >= 0) N(@OP(bindFramebuffer), this._i, t, n); };
  M.checkFramebufferStatus = function checkFramebufferStatus(t) { return N(@OP(checkFramebufferStatus), this._i, t); };
  M.framebufferRenderbuffer = function framebufferRenderbuffer(t, a, rt, r) { var n = nm(this, r, PR); if (n >= 0) N(@OP(framebufferRenderbuffer), this._i, t, a, rt, n); };
  M.framebufferTexture2D = function framebufferTexture2D(t, a, tt, tex, l) { var n = nm(this, tex, PT); if (n >= 0) N(@OP(framebufferTexture2D), this._i, t, a, tt, n, l); };
  M.getFramebufferAttachmentParameter = function getFramebufferAttachmentParameter(t, a, p) {
    var r = N(@OP(getFramebufferAttachmentParameter), this._i, t, a, p);
    if (r && typeof r === 'object' && r.length === 2 && typeof r[0] === 'string') return this._o[r[1]] || null;
    return r;
  };
  M.createRenderbuffer = function createRenderbuffer() { return wrap(this, PR, N(@OP(createRenderbuffer), this._i)); };
  M.deleteRenderbuffer = function deleteRenderbuffer(r) { var n = nm(this, r, PR); if (n > 0) { r._d = true; N(@OP(deleteRenderbuffer), this._i, n); } };
  M.isRenderbuffer = function isRenderbuffer(r) { var n = nm(this, r, PR); return n > 0 && !r._d && !!N(@OP(isRenderbuffer), this._i, n); };
  M.bindRenderbuffer = function bindRenderbuffer(t, r) { var n = nm(this, r, PR); if (n >= 0) N(@OP(bindRenderbuffer), this._i, t, n); };
  M.renderbufferStorage = function renderbufferStorage(t, f, w, h) { N(@OP(renderbufferStorage), this._i, t, f, w, h); };
  M.getRenderbufferParameter = function getRenderbufferParameter(t, p) { return N(@OP(getRenderbufferParameter), this._i, t, p); };
  M.readPixels = function readPixels(x, y, w, h, f, t, px, off) {
    if (this._v === 2 && typeof px === 'number') { N(@OP(readPixelsPBO), this._i, x, y, w, h, f, t, px); return; }
    if (!px || !ArrayBuffer.isView(px)) throw new TypeError("Argument 7 ('pixels') to WebGLRenderingContext.readPixels must be an instance of ArrayBufferView");
    N(@OP(readPixels), this._i, x, y, w, h, f, t, px, off || 0);
  };
  M2.blitFramebuffer = function blitFramebuffer(a, b, c, d, e, f, g, h, m, fl) { N(@OP(blitFramebuffer), this._i, a, b, c, d, e, f, g, h, m, fl); drew(this); };
  M2.framebufferTextureLayer = function framebufferTextureLayer(t, a, tex, l, layer) { var n = nm(this, tex, PT); if (n >= 0) N(@OP(framebufferTextureLayer), this._i, t, a, n, l, layer); };
  M2.invalidateFramebuffer = function invalidateFramebuffer(t, a) { N(@OP(invalidateFramebuffer), this._i, t); };
  M2.invalidateSubFramebuffer = function invalidateSubFramebuffer(t, a) { N(@OP(invalidateFramebuffer), this._i, t); };
  M2.readBuffer = function readBuffer(s) { N(@OP(readBuffer), this._i, s); };
  M2.getInternalformatParameter = function getInternalformatParameter(t, f, p) { var r = N(@OP(getInternalformatParameter), this._i, t, f, p); return r ? new Int32Array(r) : null; };
  M2.renderbufferStorageMultisample = function renderbufferStorageMultisample(t, s, f, w, h) { N(@OP(renderbufferStorageMultisample), this._i, t, s, f, w, h); };

  // ---- WebGL 2 buffers ----
  M2.copyBufferSubData = function copyBufferSubData(r, w, ro, wo, s) { N(@OP(copyBufferSubData), this._i, r, w, ro, wo, s); };
  M2.getBufferSubData = function getBufferSubData(t, so, dst, dOff, len) {
    if (!dst || !ArrayBuffer.isView(dst)) throw new TypeError("Argument 3 ('dstBuffer') to WebGL2RenderingContext.getBufferSubData must be an instance of ArrayBufferView");
    N(@OP(getBufferSubData), this._i, t, so, dst, dOff || 0, len || 0);
  };
  M2.bindBufferBase = function bindBufferBase(t, i, b) { var n = nm(this, b, PB); if (n >= 0) N(@OP(bindBufferBase), this._i, t, i, n); };
  M2.bindBufferRange = function bindBufferRange(t, i, b, o, s) { var n = nm(this, b, PB); if (n >= 0) N(@OP(bindBufferRange), this._i, t, i, n, o, s); };
  M2.getIndexedParameter = function getIndexedParameter(t, i) {
    var r = N(@OP(getIndexedParameter), this._i, t, i);
    if (t === 0x8A28 || t === 0x8C8F) return r ? this._o[r] || null : null;
    return r;
  };
  M2.getFragDataLocation = function getFragDataLocation(p, name) { var n = nm(this, p, PP); return n > 0 ? N(@OP(getFragDataLocation), this._i, n, String(name)) : -1; };
  M2.getUniformIndices = function getUniformIndices(p, names) {
    var n = nm(this, p, PP); if (n <= 0) return null;
    var a = [@OP(getUniformIndices), this._i, n];
    for (var i = 0; i < names.length; i++) a.push(String(names[i]));
    return N.apply(null, a);
  };
  M2.getActiveUniforms = function getActiveUniforms(p, idx, pn) {
    var n = nm(this, p, PP); if (n <= 0) return null;
    var a = [@OP(getActiveUniforms), this._i, n, pn];
    for (var i = 0; i < idx.length; i++) a.push(idx[i]);
    var r = N.apply(null, a);
    if (!r) return null;
    if (pn === 0x8A3E) return r.map(function (x) { return !!x; });
    return r;
  };
  M2.getUniformBlockIndex = function getUniformBlockIndex(p, name) { var n = nm(this, p, PP); return n > 0 ? N(@OP(getUniformBlockIndex), this._i, n, String(name)) : 0xFFFFFFFF; };
  M2.getActiveUniformBlockParameter = function getActiveUniformBlockParameter(p, b, pn) {
    var n = nm(this, p, PP); if (n <= 0) return null;
    var r = N(@OP(getActiveUniformBlockParameter), this._i, n, b, pn);
    if (r && typeof r === 'object' && r[0] === 'u32') return new Uint32Array(r.slice(1));
    return r;
  };
  M2.getActiveUniformBlockName = function getActiveUniformBlockName(p, b) { var n = nm(this, p, PP); return n > 0 ? N(@OP(getActiveUniformBlockName), this._i, n, b) : null; };
  M2.uniformBlockBinding = function uniformBlockBinding(p, b, bind) { var n = nm(this, p, PP); if (n > 0) N(@OP(uniformBlockBinding), this._i, n, b, bind); };

  // ---- WebGL 2 objects ----
  M2.createVertexArray = function createVertexArray() { return wrap(this, PV, N(@OP(createVertexArray), this._i)); };
  M2.deleteVertexArray = function deleteVertexArray(v) { var n = nm(this, v, PV); if (n > 0) { v._d = true; N(@OP(deleteVertexArray), this._i, n); } };
  M2.isVertexArray = function isVertexArray(v) { var n = nm(this, v, PV); return n > 0 && !v._d && !!N(@OP(isVertexArray), this._i, n); };
  M2.bindVertexArray = function bindVertexArray(v) { var n = nm(this, v, PV); if (n >= 0) N(@OP(bindVertexArray), this._i, n); };
  M2.createQuery = function createQuery() { return wrap(this, PQ, N(@OP(createQuery), this._i)); };
  M2.deleteQuery = function deleteQuery(q) { var n = nm(this, q, PQ); if (n > 0) { q._d = true; N(@OP(deleteQuery), this._i, n); } };
  M2.isQuery = function isQuery(q) { var n = nm(this, q, PQ); return n > 0 && !q._d && !!N(@OP(isQuery), this._i, n); };
  M2.beginQuery = function beginQuery(t, q) { var n = nm(this, q, PQ); if (n > 0) N(@OP(beginQuery), this._i, t, n); else N(@OP(setError), this._i, 0x0502); };
  M2.endQuery = function endQuery(t) { N(@OP(endQuery), this._i, t); };
  M2.getQuery = function getQuery(t, p) { var r = N(@OP(getQuery), this._i, t, p); return r ? this._o[r] || null : null; };
  M2.getQueryParameter = function getQueryParameter(q, p) { var n = nm(this, q, PQ); return n > 0 ? N(@OP(getQueryParameter), this._i, n, p) : null; };
  M2.createSampler = function createSampler() { return wrap(this, PSa, N(@OP(createSampler), this._i)); };
  M2.deleteSampler = function deleteSampler(s) { var n = nm(this, s, PSa); if (n > 0) { s._d = true; N(@OP(deleteSampler), this._i, n); } };
  M2.isSampler = function isSampler(s) { var n = nm(this, s, PSa); return n > 0 && !s._d && !!N(@OP(isSampler), this._i, n); };
  M2.bindSampler = function bindSampler(u, s) { var n = nm(this, s, PSa); if (n >= 0) N(@OP(bindSampler), this._i, u, n); };
  M2.samplerParameteri = function samplerParameteri(s, p, v) { var n = nm(this, s, PSa); if (n > 0) N(@OP(samplerParameteri), this._i, n, p, v); };
  M2.samplerParameterf = function samplerParameterf(s, p, v) { var n = nm(this, s, PSa); if (n > 0) N(@OP(samplerParameterf), this._i, n, p, +v); };
  M2.getSamplerParameter = function getSamplerParameter(s, p) { var n = nm(this, s, PSa); return n > 0 ? N(@OP(getSamplerParameter), this._i, n, p) : null; };
  M2.fenceSync = function fenceSync(c, f) { return wrap(this, PSy, N(@OP(fenceSync), this._i, c, f)); };
  M2.isSync = function isSync(s) { var n = nm(this, s, PSy); return n > 0 && !s._d && !!N(@OP(isSync), this._i, n); };
  M2.deleteSync = function deleteSync(s) { var n = nm(this, s, PSy); if (n > 0) { s._d = true; N(@OP(deleteSync), this._i, n); } };
  M2.clientWaitSync = function clientWaitSync(s, f, t) { var n = nm(this, s, PSy); return n > 0 ? N(@OP(clientWaitSync), this._i, n, f, t) : 0x911D; };
  M2.waitSync = function waitSync(s, f, t) { nm(this, s, PSy); };
  M2.getSyncParameter = function getSyncParameter(s, p) { var n = nm(this, s, PSy); return n > 0 ? N(@OP(getSyncParameter), this._i, n, p) : null; };
  M2.createTransformFeedback = function createTransformFeedback() { return wrap(this, PTF, N(@OP(createTransformFeedback), this._i)); };
  M2.deleteTransformFeedback = function deleteTransformFeedback(t) { var n = nm(this, t, PTF); if (n > 0) { t._d = true; N(@OP(deleteTransformFeedback), this._i, n); } };
  M2.isTransformFeedback = function isTransformFeedback(t) { var n = nm(this, t, PTF); return n > 0 && !t._d && !!N(@OP(isTransformFeedback), this._i, n); };
  M2.bindTransformFeedback = function bindTransformFeedback(tg, t) { var n = nm(this, t, PTF); if (n >= 0) N(@OP(bindTransformFeedback), this._i, tg, n); };
  M2.beginTransformFeedback = function beginTransformFeedback(m) { N(@OP(beginTransformFeedback), this._i, m); };
  M2.endTransformFeedback = function endTransformFeedback() { N(@OP(endTransformFeedback), this._i); };
  M2.pauseTransformFeedback = function pauseTransformFeedback() { N(@OP(pauseTransformFeedback), this._i); };
  M2.resumeTransformFeedback = function resumeTransformFeedback() { N(@OP(resumeTransformFeedback), this._i); };
  M2.transformFeedbackVaryings = function transformFeedbackVaryings(p, v, m) {
    var n = nm(this, p, PP); if (n <= 0) return;
    var a = [@OP(transformFeedbackVaryings), this._i, n, m];
    for (var i = 0; i < v.length; i++) a.push(String(v[i]));
    N.apply(null, a);
  };
  M2.getTransformFeedbackVarying = function getTransformFeedbackVarying(p, i) { return null; };

  // ---- parameters ----
  var objParams = { 0x8894: 1, 0x8895: 1, 0x8B8D: 1, 0x8CA6: 1, 0x8CA7: 1, 0x8069: 1, 0x8514: 1, 0x85B5: 1, 0x8919: 1, 0x8CAA: 1,
                    0x8F36: 1, 0x8F37: 1, 0x88ED: 1, 0x88EF: 1, 0x8A28: 1, 0x8E25: 1, 0x8C8F: 1, 0x806A: 1, 0x8C1D: 1 };
  var f32Params = { 0x0C22: 1, 0x8005: 1, 0x0B70: 1, 0x846D: 1, 0x846E: 1 };
  var i32Params = { 0x0BA2: 1, 0x0C10: 1, 0x0D3A: 1 };
  M.getParameter = function getParameter(p) {
    if (this._lost) return null;
    var r = N(@OP(getParameter), this._i, p);
    if (objParams[p]) return r ? this._o[r] || null : null;
    if (r && typeof r === 'object') {
      if (f32Params[p]) return new Float32Array(r);
      if (i32Params[p]) return new Int32Array(r);
      if (r[0] === 'u32') return new Uint32Array(r.slice(1));
      return r;
    }
    return r === undefined ? null : r;
  };
  M.getSupportedExtensions = function getSupportedExtensions() { return this._lost ? null : N(@OP(supportedExtensions), this._i); };

  // ---- extensions ----
  function ext(c, name) {
    var E = {};
    function k(o) { for (var key in o) hid(E, key, o[key]); }
    function f(name2, fn) { hid(E, name2, named(fn, name2)); }
    switch (name) {
      case 'ANGLE_instanced_arrays':
        k({ VERTEX_ATTRIB_ARRAY_DIVISOR_ANGLE: 0x88FE });
        f('drawArraysInstancedANGLE', function (m, fi, cn, n) { N(@OP(drawArraysInstanced), c._i, m, fi, cn, n); drew(c); });
        f('drawElementsInstancedANGLE', function (m, cn, t, o, n) { N(@OP(drawElementsInstanced), c._i, m, cn, t, o, n); drew(c); });
        f('vertexAttribDivisorANGLE', function (i, d) { N(@OP(vertexAttribDivisor), c._i, i, d); });
        break;
      case 'OES_vertex_array_object':
        k({ VERTEX_ARRAY_BINDING_OES: 0x85B5 });
        f('createVertexArrayOES', function () { return wrap(c, PV, N(@OP(createVertexArray), c._i)); });
        f('deleteVertexArrayOES', function (v) { var n = nm(c, v, PV); if (n > 0) { v._d = true; N(@OP(deleteVertexArray), c._i, n); } });
        f('isVertexArrayOES', function (v) { var n = nm(c, v, PV); return n > 0 && !v._d && !!N(@OP(isVertexArray), c._i, n); });
        f('bindVertexArrayOES', function (v) { var n = nm(c, v, PV); if (n >= 0) N(@OP(bindVertexArray), c._i, n); });
        break;
      case 'WEBGL_draw_buffers':
        var dk = { MAX_COLOR_ATTACHMENTS_WEBGL: 0x8CDF, MAX_DRAW_BUFFERS_WEBGL: 0x8824 };
        for (var di = 0; di < 16; di++) { dk['COLOR_ATTACHMENT' + di + '_WEBGL'] = 0x8CE0 + di; dk['DRAW_BUFFER' + di + '_WEBGL'] = 0x8825 + di; }
        k(dk);
        f('drawBuffersWEBGL', function (list) { var a = [@OP(drawBuffers), c._i]; for (var i = 0; i < list.length; i++) a.push(list[i]); N.apply(null, a); });
        break;
      case 'WEBGL_lose_context':
        f('loseContext', function () { loseContext(c); });
        f('restoreContext', function () { restoreContext(c); });
        break;
      case 'WEBGL_debug_renderer_info': k({ UNMASKED_VENDOR_WEBGL: 0x9245, UNMASKED_RENDERER_WEBGL: 0x9246 }); break;
      case 'WEBGL_debug_shaders':
        f('getTranslatedShaderSource', function (s) { var n = nm(c, s, PS); return n > 0 ? N(@OP(getTranslatedShaderSource), c._i, n) : ''; });
        break;
      case 'EXT_texture_filter_anisotropic': k({ TEXTURE_MAX_ANISOTROPY_EXT: 0x84FE, MAX_TEXTURE_MAX_ANISOTROPY_EXT: 0x84FF }); break;
      case 'OES_standard_derivatives': k({ FRAGMENT_SHADER_DERIVATIVE_HINT_OES: 0x8B8B }); break;
      case 'EXT_blend_minmax': k({ MIN_EXT: 0x8007, MAX_EXT: 0x8008 }); break;
      case 'OES_texture_half_float': k({ HALF_FLOAT_OES: 0x8D61 }); break;
      case 'WEBGL_depth_texture': k({ UNSIGNED_INT_24_8_WEBGL: 0x84FA }); break;
      case 'EXT_sRGB': k({ SRGB_EXT: 0x8C40, SRGB_ALPHA_EXT: 0x8C42, SRGB8_ALPHA8_EXT: 0x8C43, FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING_EXT: 0x8210 }); break;
      case 'WEBGL_color_buffer_float': k({ RGBA32F_EXT: 0x8814, FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE_EXT: 0x8211, UNSIGNED_NORMALIZED_EXT: 0x8C17 }); break;
      case 'EXT_color_buffer_half_float': k({ RGBA16F_EXT: 0x881A, RGB16F_EXT: 0x881B, FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE_EXT: 0x8211, UNSIGNED_NORMALIZED_EXT: 0x8C17 }); break;
      case 'KHR_parallel_shader_compile': k({ COMPLETION_STATUS_KHR: 0x91B1 }); break;
      case 'EXT_texture_mirror_clamp_to_edge': k({ MIRROR_CLAMP_TO_EDGE_EXT: 0x8743 }); break;
      case 'WEBGL_compressed_texture_etc1': k({ COMPRESSED_RGB_ETC1_WEBGL: 0x8D64 }); break;
      case 'WEBGL_compressed_texture_pvrtc': case 'WEBKIT_WEBGL_compressed_texture_pvrtc':
        k({ COMPRESSED_RGB_PVRTC_4BPPV1_IMG: 0x8C00, COMPRESSED_RGB_PVRTC_2BPPV1_IMG: 0x8C01, COMPRESSED_RGBA_PVRTC_4BPPV1_IMG: 0x8C02, COMPRESSED_RGBA_PVRTC_2BPPV1_IMG: 0x8C03 });
        break;
      case 'WEBGL_compressed_texture_etc':
        k({ COMPRESSED_R11_EAC: 0x9270, COMPRESSED_SIGNED_R11_EAC: 0x9271, COMPRESSED_RG11_EAC: 0x9272, COMPRESSED_SIGNED_RG11_EAC: 0x9273,
            COMPRESSED_RGB8_ETC2: 0x9274, COMPRESSED_SRGB8_ETC2: 0x9275, COMPRESSED_RGB8_PUNCHTHROUGH_ALPHA1_ETC2: 0x9276,
            COMPRESSED_SRGB8_PUNCHTHROUGH_ALPHA1_ETC2: 0x9277, COMPRESSED_RGBA8_ETC2_EAC: 0x9278, COMPRESSED_SRGB8_ALPHA8_ETC2_EAC: 0x9279 });
        break;
      case 'WEBGL_compressed_texture_astc':
        var ak = {}, sizes = ['4x4', '5x4', '5x5', '6x5', '6x6', '8x5', '8x6', '8x8', '10x5', '10x6', '10x8', '10x10', '12x10', '12x12'];
        for (var ai = 0; ai < sizes.length; ai++) { ak['COMPRESSED_RGBA_ASTC_' + sizes[ai] + '_KHR'] = 0x93B0 + ai; ak['COMPRESSED_SRGB8_ALPHA8_ASTC_' + sizes[ai] + '_KHR'] = 0x93D0 + ai; }
        k(ak);
        f('getSupportedProfiles', function () { return ['ldr']; });
        break;
      case 'WEBGL_multi_draw':
        f('multiDrawArraysWEBGL', function (m, fl, fo, cl, co, n) { for (var i = 0; i < n; i++) N(@OP(drawArrays), c._i, m, fl[fo + i], cl[co + i]); drew(c); });
        f('multiDrawElementsWEBGL', function (m, cl, co, t, ol, oo, n) { for (var i = 0; i < n; i++) N(@OP(drawElements), c._i, m, cl[co + i], t, ol[oo + i]); drew(c); });
        f('multiDrawArraysInstancedWEBGL', function (m, fl, fo, cl, co, il, io, n) { for (var i = 0; i < n; i++) N(@OP(drawArraysInstanced), c._i, m, fl[fo + i], cl[co + i], il[io + i]); drew(c); });
        f('multiDrawElementsInstancedWEBGL', function (m, cl, co, t, ol, oo, il, io, n) { for (var i = 0; i < n; i++) N(@OP(drawElementsInstanced), c._i, m, cl[co + i], t, ol[oo + i], il[io + i]); drew(c); });
        break;
      case 'EXT_clip_control':
        k({ LOWER_LEFT_EXT: 0x8CA1, UPPER_LEFT_EXT: 0x8CA2, NEGATIVE_ONE_TO_ONE_EXT: 0x935E, ZERO_TO_ONE_EXT: 0x935F, CLIP_ORIGIN_EXT: 0x935C, CLIP_DEPTH_MODE_EXT: 0x935D });
        f('clipControlEXT', function (o, d) { });
        break;
      case 'EXT_depth_clamp': k({ DEPTH_CLAMP_EXT: 0x864F }); break;
      case 'EXT_polygon_offset_clamp':
        k({ POLYGON_OFFSET_CLAMP_EXT: 0x8E1B });
        f('polygonOffsetClampEXT', function (fa, u, cl) { N(@OP(polygonOffset), c._i, +fa, +u); });
        break;
      case 'WEBGL_polygon_mode':
        k({ POLYGON_MODE_WEBGL: 0x0B40, POLYGON_OFFSET_LINE_WEBGL: 0x2A02, LINE_WEBGL: 0x1B01, FILL_WEBGL: 0x1B02 });
        f('polygonModeWEBGL', function (face, mode) { });
        break;
      case 'WEBGL_provoking_vertex':
        k({ FIRST_VERTEX_CONVENTION_WEBGL: 0x8E4D, LAST_VERTEX_CONVENTION_WEBGL: 0x8E4E, PROVOKING_VERTEX_WEBGL: 0x8E4F });
        f('provokingVertexWEBGL', function (m) { });
        break;
      case 'OES_draw_buffers_indexed':
        f('enableiOES', function (t, i) { if (i === 0) N(@OP(enable), c._i, t); });
        f('disableiOES', function (t, i) { if (i === 0) N(@OP(disable), c._i, t); });
        f('blendEquationiOES', function (i, m) { if (i === 0) N(@OP(blendEquationSeparate), c._i, m, m); });
        f('blendEquationSeparateiOES', function (i, a, b) { if (i === 0) N(@OP(blendEquationSeparate), c._i, a, b); });
        f('blendFunciOES', function (i, s, d) { if (i === 0) N(@OP(blendFuncSeparate), c._i, s, d, s, d); });
        f('blendFuncSeparateiOES', function (i, a, b, cc, d) { if (i === 0) N(@OP(blendFuncSeparate), c._i, a, b, cc, d); });
        f('colorMaskiOES', function (i, r, g, b, a) { if (i === 0) N(@OP(colorMask), c._i, r ? 1 : 0, g ? 1 : 0, b ? 1 : 0, a ? 1 : 0); });
        break;
      case 'WEBGL_blend_func_extended':
        k({ SRC1_COLOR_WEBGL: 0x88F9, SRC1_ALPHA_WEBGL: 0x8589, ONE_MINUS_SRC1_COLOR_WEBGL: 0x88FA, ONE_MINUS_SRC1_ALPHA_WEBGL: 0x88FB, MAX_DUAL_SOURCE_DRAW_BUFFERS_WEBGL: 0x88FC });
        break;
      case 'WEBGL_clip_cull_distance':
        k({ MAX_CLIP_DISTANCES_WEBGL: 0x0D32, MAX_CULL_DISTANCES_WEBGL: 0x82F9, MAX_COMBINED_CLIP_AND_CULL_DISTANCES_WEBGL: 0x82FA,
            CLIP_DISTANCE0_WEBGL: 0x3000, CLIP_DISTANCE1_WEBGL: 0x3001, CLIP_DISTANCE2_WEBGL: 0x3002, CLIP_DISTANCE3_WEBGL: 0x3003,
            CLIP_DISTANCE4_WEBGL: 0x3004, CLIP_DISTANCE5_WEBGL: 0x3005, CLIP_DISTANCE6_WEBGL: 0x3006, CLIP_DISTANCE7_WEBGL: 0x3007 });
        break;
      case 'EXT_texture_norm16':
        k({ R16_EXT: 0x822A, RG16_EXT: 0x822C, RGB16_EXT: 0x8054, RGBA16_EXT: 0x805B, R16_SNORM_EXT: 0x8F98, RG16_SNORM_EXT: 0x8F99, RGB16_SNORM_EXT: 0x8F9A, RGBA16_SNORM_EXT: 0x8F9B });
        break;
      case 'WEBGL_stencil_texturing': k({ DEPTH_STENCIL_TEXTURE_MODE_WEBGL: 0x90EA, STENCIL_INDEX_WEBGL: 0x1901 }); break;
      default: break;
    }
    return E;
  }
  M.getExtension = function getExtension(name) {
    if (this._lost) return null;
    name = String(name);
    var key = name.toLowerCase();
    if (this._x[key] !== undefined) return this._x[key];
    if (!N(@OP(getExtension), this._i, name)) return null;
    var list = N(@OP(supportedExtensions), this._i) || [];
    var real = name;
    for (var i = 0; i < list.length; i++) if (list[i].toLowerCase() === key) real = list[i];
    var e = ext(this, real);
    this._x[key] = e;
    return e;
  };

  // ---- context loss ----
  function loseContext(c) {
    if (c._lost) return;
    N(@OP(loseContext), c._i);
    c._lost = true;
    var cv = c._cv;
    setTimeout(function () {
      try {
        var ev = (typeof WebGLContextEvent === 'function' && WebGLContextEvent.prototype) ? Object.create(WebGLContextEvent.prototype) : null;
        var e = new Event('webglcontextlost', { cancelable: true });
        try { Object.defineProperty(e, 'statusMessage', { value: '', configurable: true }); } catch (x) {}
        if (cv && cv.dispatchEvent) cv.dispatchEvent(e);
        c._restorable = e.defaultPrevented;
        void ev;
      } catch (x) {}
    }, 0);
  }
  function restoreContext(c) {
    if (!c._lost || !c._restorable) return;
    N(@OP(restoreContext), c._i);
    setTimeout(function () {
      c._lost = false;
      try { var e = new Event('webglcontextrestored'); if (c._cv && c._cv.dispatchEvent) c._cv.dispatchEvent(e); } catch (x) {}
    }, 0);
  }

  // ---- install on the prototypes ----
  function def(p, name, fn) {
    try { Object.defineProperty(p, name, { value: fn, writable: true, enumerable: true, configurable: true }); } catch (e) { try { p[name] = fn; } catch (e2) {} }
  }
  function acc(p, name, get) {
    try { Object.defineProperty(p, name, { get: named(get, 'get ' + name), enumerable: true, configurable: true }); } catch (e) {}
  }
  function install(p, webgl2) {
    var k;
    for (k in M) def(p, k, M[k]);
    if (webgl2) for (k in M2) def(p, k, M2[k]);
    acc(p, 'canvas', function () { return this._cv || null; });
    acc(p, 'drawingBufferWidth', function () { var r = N(@OP(drawingBufferSize), this._i); return r ? r[0] : 0; });
    acc(p, 'drawingBufferHeight', function () { var r = N(@OP(drawingBufferSize), this._i); return r ? r[1] : 0; });
    try {
      Object.defineProperty(p, 'drawingBufferColorSpace', { get: named(function () { return this._cs || 'srgb'; }, 'get drawingBufferColorSpace'),
        set: named(function (v) { v = String(v); if (v === 'srgb' || v === 'display-p3') this._cs = v; }, 'set drawingBufferColorSpace'), enumerable: true, configurable: true });
      Object.defineProperty(p, 'unpackColorSpace', { get: named(function () { return this._ucs || 'srgb'; }, 'get unpackColorSpace'),
        set: named(function (v) { v = String(v); if (v === 'srgb' || v === 'display-p3') this._ucs = v; }, 'set unpackColorSpace'), enumerable: true, configurable: true });
    } catch (e) {}
  }
  install(W1.prototype, false);
  if (hasW2) install(W2.prototype, true);

  // ---- getContext ----
  function bool(v, d) { return v === undefined ? d : !!v; }
  window.__rnWebGLGetContext = function (canvas, type, attrs) {
    var v = type === 'webgl2' ? 2 : 1;
    if (v === 2 && !hasW2) return null;
    var cur = canvas.__rnGLCtx;
    if (cur) return cur._v === v ? cur : null;
    if (canvas.__rnCtxKind && canvas.__rnCtxKind !== 'webgl') return null;
    var a = attrs && typeof attrs === 'object' ? attrs : {};
    var at = { alpha: bool(a.alpha, true), depth: bool(a.depth, true), stencil: bool(a.stencil, false), antialias: bool(a.antialias, true),
               premultipliedAlpha: bool(a.premultipliedAlpha, true), preserveDrawingBuffer: bool(a.preserveDrawingBuffer, false),
               powerPreference: a.powerPreference === 'low-power' || a.powerPreference === 'high-performance' ? a.powerPreference : 'default',
               failIfMajorPerformanceCaveat: bool(a.failIfMajorPerformanceCaveat, false), desynchronized: bool(a.desynchronized, false) };
    var id = N(@OP(create), canvas, v, at.alpha ? 1 : 0, at.depth ? 1 : 0, at.stencil ? 1 : 0, at.antialias ? 1 : 0,
               at.premultipliedAlpha ? 1 : 0, at.preserveDrawingBuffer ? 1 : 0);
    if (!id) return null;
    var ctx = Object.create(v === 2 ? W2.prototype : W1.prototype);
    hid(ctx, '_i', id); hid(ctx, '_v', v); hid(ctx, '_cv', canvas); hid(ctx, '_a', at); hid(ctx, '_o', Object.create(null));
    hid(ctx, '_x', Object.create(null)); hid(ctx, '_p', false); hid(ctx, '_lost', false); hid(ctx, '_restorable', false);
    hid(ctx, '_cs', 'srgb'); hid(ctx, '_ucs', 'srgb');
    hid(canvas, '__rnGLCtx', ctx);
    hid(canvas, '__rnCtxKind', 'webgl');
    return ctx;
  };
  window.__rnWebGLDataURL = function (canvas, type, quality) {
    var c = canvas.__rnGLCtx;
    if (!c || c._lost) return 'data:,';
    var t = type === undefined || type === null ? 'image/png' : String(type).toLowerCase();
    if (t !== 'image/jpeg') t = 'image/png';
    return N(@OP(dataURL), c._i, t, typeof quality === 'number' ? quality : -1);
  };
  window.__rnWebGLPresentAll = presentAll;
})();
"""#
}
