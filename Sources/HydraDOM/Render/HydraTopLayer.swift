import Foundation
import CoreGraphics
#if canImport(UIKit)
import UIKit
#endif
import SwiftUI
import Just

// MARK: - Popover API + top layer on HydraDOM pages
//
// This follows
// the HTML spec as Safari 26 does:
//   * script side (`shim`, page realm, installed before the page's first script): the `popover` IDL attribute,
//     `showPopover` / `hidePopover` / `togglePopover`, `popoverTargetElement` / `popoverTargetAction`, `popovertarget`
//     buttons (activation behaviour on click), the auto-popover stack ("hide all popovers until"), light dismiss
//     (pointerdown + pointerup / click outside the topmost auto popover), Escape, `beforetoggle` (cancelable when
//     opening) and the coalesced `toggle` task with `ToggleEvent { oldState, newState }`; `<dialog>`'s `showModal`
//     joins the top layer (modal flag, auto popovers hidden, `cancel` + close on Escape / `requestClose`), `close`
//     leaves it.
//   * native side (`__hydraTopLayer(el, kind)`, taken by the shim and deleted from the global): the element's hidden
//     `__toplayer` attribute ("popover <seq>" / "modal <seq>", written by the host so no MutationObserver sees it) and
//     the per-document top-layer order (`stack(document:)`), then the page's mutation notice (restyle).
//   * style: `:popover-open` / `:modal` match the attribute (package selector engine), the UA rules for `[popover]`,
//     `dialog:modal` and `::backdrop` are `applyUADefaults`, and an element's `::backdrop` rules are resolved into
//     `backdrops` (StyleResolver pseudo loop).
//   * paint (HydraDisplayListBuilder): top-layer elements leave their stacking context and paint last at the root, in
//     top-layer order, each over its `::backdrop` (a viewport-fixed fill; a modal's also takes the taps, which go to
//     the dialog as in WebKit); their containing block is the viewport.
// `HYDRADOM_TOP_LAYER_LEGACY=1` = none of it (old: `[popover]` painted in place, `showModal` in place, no
// `showPopover`); `HYDRADOM_TOP_LAYER_DEBUG=1` prints `[HydraTopLayer] …`.
nonisolated enum HydraTopLayer {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_TOP_LAYER_LEGACY"] == "1"
        if on { print("[HydraTopLayer] off: no popover API, no top layer (HYDRADOM_TOP_LAYER_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_TOP_LAYER_DEBUG"] == "1"
    static let attribute = "__toplayer"

    // MARK: Registry (page thread writes, build / style threads read)

    private struct Entry { let ref: HWeakRef; let id: UUID; let seq: Int; var node: HNode? { ref.wrappedValue } }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stacks: [UUID: [Entry]] = [:]
    nonisolated(unsafe) private static var nextSeq = 1
    nonisolated(unsafe) private static var backdropStyles: [UUID: ResolvedStyle] = [:]

    /// The kind an element is in the top layer as ("popover" / "modal"), from its attribute.
    static func kind(_ node: HNode) -> String? {
        guard !legacy, node.nodeType == .element, let v = node.attributeValue(attribute) else { return nil }
        return v.split(separator: " ").first.map(String.init)
    }
    static func isInTopLayer(_ node: HNode) -> Bool { kind(node) != nil }

    /// The document's top layer, bottom first, connected elements only.
    static func stack(document: HNode) -> [HNode] {
        guard !legacy else { return [] }
        lock.lock(); let list = stacks[document.id] ?? []; lock.unlock()
        var out: [HNode] = []
        for e in list {
            guard let n = e.node, n.attributeValue(attribute) != nil, isConnected(n, to: document) else { continue }
            out.append(n)
        }
        return out
    }

    private static func isConnected(_ node: HNode, to document: HNode) -> Bool {
        var cur: HNode? = node.parent
        var hops = 0
        while let c = cur, hops < 4096 {
            if c == document { return true }
            cur = c.parent
            hops += 1
        }
        return false
    }

    private static func documentOf(_ node: HNode) -> HNode? {
        var cur: HNode? = node
        var hops = 0
        while let c = cur, hops < 4096 {
            if c.nodeType == .document { return c }
            cur = c.parent
            hops += 1
        }
        return nil
    }

    /// Adds `node` on top (kind non-empty) or removes it (kind empty): the attribute, then the order.
    static func set(_ node: HNode, kind: String) {
        guard let document = documentOf(node) else {
            if node.attributeValue(attribute) != nil { node.removeAttribute(name: attribute) }
            return
        }
        lock.lock()
        var list = (stacks[document.id] ?? []).filter { $0.id != node.id && $0.node != nil }
        var seq = 0
        if !kind.isEmpty {
            seq = nextSeq; nextSeq += 1
            list.append(Entry(ref: HWeakRef(wrappedValue: node), id: node.id, seq: seq))
        }
        stacks[document.id] = list
        if kind.isEmpty { backdropStyles[node.id] = nil }
        lock.unlock()
        if kind.isEmpty {
            if node.attributeValue(attribute) != nil { node.removeAttribute(name: attribute) }
        } else {
            node.setAttribute(name: attribute, value: "\(kind) \(seq)")
        }
        if debug { print("[HydraTopLayer] \(kind.isEmpty ? "remove" : "add \(kind)") <\(node.tagName ?? "?") id=\(node.attributeValue("id") ?? "")> depth \(list.count)") }
    }

    // MARK: ::backdrop styles (StyleResolver writes, the builder reads)

    static func setBackdrop(_ style: ResolvedStyle?, for node: HNode) {
        lock.lock(); backdropStyles[node.id] = style; lock.unlock()
    }
    static func backdrop(of node: HNode) -> ResolvedStyle? {
        lock.lock(); defer { lock.unlock() }
        return backdropStyles[node.id]
    }

    #if canImport(UIKit)
    /// The `::backdrop` fill: an author `::backdrop` rule's `background-color`, else the UA one (WebKit html.css
    /// `dialog::backdrop { background: rgba(0, 0, 0, 0.1) }`; a popover's backdrop is transparent). With its opacity.
    static func backdropColor(of node: HNode) -> UIColor? {
        let style = backdrop(of: node)
        var color: UIColor?
        if let c = style?.backgroundColor { color = UIColor(c) }
        else if kind(node) == "modal" { color = UIColor(red: 0, green: 0, blue: 0, alpha: 0.1) }
        guard var out = color else { return nil }
        if let o = style?.opacity, o < 1 { out = out.withAlphaComponent(out.cgColor.alpha * max(0, o)) }
        return out.cgColor.alpha > 0.001 ? out : nil
    }
    #endif

    // MARK: UA sheet (StyleResolver, after the tag defaults)

    /// WebKit html.css:
    ///   [popover] { position: fixed; inset: 0; width: fit-content; height: fit-content; margin: auto; border: solid;
    ///               padding: 0.25em; overflow: auto; color: CanvasText; background-color: Canvas }
    ///   [popover]:not(:popover-open):not(dialog[open]) { display: none }
    ///   dialog:popover-open { display: block }
    ///   dialog:modal { position: fixed; overflow: auto; inset-block: 0;
    ///                  max-width: calc(100% - 6px - 2em); max-height: calc(100% - 6px - 2em) }
    static func applyUADefaults(_ node: HNode, tag: String, to style: inout ResolvedStyle) {
        guard !legacy else { return }
        let kind = self.kind(node)
        if node.attributeValue("popover") != nil {
            style.position = .fixed
            style.top = 0; style.right = 0; style.bottom = 0; style.left = 0
            style.widthSizing = .fitContent
            style.heightSizing = .fitContent
            style.marginAutoX = true
            style.marginAutoY = true
            style.border = CSSBorder(width: 3, color: nil, style: "solid")
            style.overflow = .auto
            style.backgroundColor = .white
            style.color = .black
            if kind == "popover" { style.display = .block }
            else if !(tag == "dialog" && node.attributeValue("open") != nil) { style.display = .none }
        }
        if tag == "dialog", kind == "modal" {
            style.position = .fixed
            style.top = 0; style.bottom = 0
            style.overflow = .auto
            style.display = .block
        }
    }

    /// `padding: 0.25em` for a popover (after the dialog's 1em, which it overrides: `[popover]` is more specific).
    static func resolveUAEmLengths(_ node: HNode, ownFontSize: CGFloat, style: inout ResolvedStyle) {
        guard !legacy, node.attributeValue("popover") != nil else { return }
        let p = 0.25 * ownFontSize
        style.padding = CSSEdgeInsets(top: p, right: p, bottom: p, left: p)
    }

    // MARK: Script side

    /// Page thread, before the page's first script (after HydraStreamViewport's dialog shim, whose `showModal` /
    /// `close` it replaces with the top-layer versions).
    static func install(_ page: JustPageHost, mutated: ((HNode) -> Void)?, attributeMutation: ((HNode, String) -> Void)?) {
        guard !legacy, let ctx = page.context else { return }
        ctx.defineFunction(on: ctx.global, name: "__hydraTopLayer", length: 2) { c, _, args in
            guard args.count >= 2, let node = hnode(host: c.hostNode(args[0])) else { return c.undefined }
            let kind = c.string(of: args[1]) ?? ""
            set(node, kind: kind)
            attributeMutation?(node, attribute)
            mutated?(node)
            return c.undefined
        }
        let v = ctx.eval(source: shim, filename: "<hydra-top-layer>")
        if v.isException || ctx.hasException {
            let e = ctx.takeException()
            print("[HydraTopLayer] shim threw")
            ctx.release(e)
        } else {
            ctx.release(v)
            if debug { print("[HydraTopLayer] shim installed") }
        }
    }

    static let shim = #"""
(function() {
  var native = globalThis.__hydraTopLayer;
  try { delete globalThis.__hydraTopLayer; } catch (e) {}
  if (typeof native !== 'function' || typeof HTMLElement === 'undefined') return;
  var HP = HTMLElement.prototype;
  if (typeof HP.showPopover === 'function' && !HP.showPopover.__hydra) return;
  var debug = false;
  function def(o, name, fn) { Object.defineProperty(o, name, { configurable: true, writable: true, enumerable: true, value: fn }); }
  function accessor(o, name, get, set) { Object.defineProperty(o, name, { configurable: true, enumerable: true, get: get, set: set }); }
  function tag(el) { return el && el.localName ? String(el.localName) : ''; }
  function domErr(msg, name) { try { return new DOMException(msg, name); } catch (e) { var x = new Error(msg); x.name = name; return x; } }
  // ToggleEvent (HTML §8.1.8.2); Safari 26 has it.
  if (typeof globalThis.ToggleEvent !== 'function') {
    var TE = function ToggleEvent(type, init) {
      if (!new.target) throw new TypeError("Constructor requires 'new' operator");
      if (arguments.length < 1) throw new TypeError('Not enough arguments');
      var ev = new Event(type, init);
      Object.setPrototypeOf(ev, new.target.prototype);
      var o = (init && init.oldState !== undefined) ? String(init.oldState) : '';
      var n = (init && init.newState !== undefined) ? String(init.newState) : '';
      Object.defineProperty(ev, '__oldState', { value: o }); Object.defineProperty(ev, '__newState', { value: n });
      return ev;
    };
    TE.prototype = Object.create(Event.prototype, { constructor: { value: TE, writable: true, configurable: true } });
    Object.defineProperty(TE.prototype, 'oldState', { configurable: true, enumerable: true, get: function() { return this.__oldState; } });
    Object.defineProperty(TE.prototype, 'newState', { configurable: true, enumerable: true, get: function() { return this.__newState; } });
    try { Object.defineProperty(TE.prototype, Symbol.toStringTag, { value: 'ToggleEvent', configurable: true }); } catch (e) {}
    Object.setPrototypeOf(TE, Event);
    Object.defineProperty(globalThis, 'ToggleEvent', { value: TE, writable: true, configurable: true });
  }
  function toggleEvent(type, oldS, newS, cancelable) {
    return new ToggleEvent(type, { oldState: oldS, newState: newS, cancelable: !!cancelable });
  }
  // State: popover showing / modal dialogs, and the stacks.
  var showing = new WeakMap();      // el -> true while its popover is showing
  var invokers = new WeakMap();     // el -> the button that opened it
  var pendingToggle = new WeakMap(); // el -> { oldState, ev }
  var autoStack = [];               // showing auto popovers, bottom first
  var modals = [];                  // open modal dialogs, bottom first
  function popoverState(el) {
    var v = el.getAttribute && el.getAttribute('popover');
    if (v === null || v === undefined) return null;
    v = String(v).toLowerCase();
    if (v === '' || v === 'auto') return 'auto';
    return 'manual';
  }
  function connected(el) { return !!(el && el.isConnected); }
  function queueToggle(el, oldS, newS) {
    var p = pendingToggle.get(el);
    if (p) { p.newState = newS; return; }
    p = { oldState: oldS, newState: newS };
    pendingToggle.set(el, p);
    setTimeout(function() {
      pendingToggle.delete(el);
      if (p.oldState === p.newState) return;
      try { el.dispatchEvent(toggleEvent('toggle', p.oldState, p.newState, false)); } catch (e) {}
    }, 0);
  }
  // HTML "check popover validity".
  function check(el, expectShowing, throws) {
    if (popoverState(el) === null) { if (throws) throw domErr('Element does not have the popover attribute', 'NotSupportedError'); return false; }
    if (!!showing.get(el) !== expectShowing) return false;
    if (!connected(el)) { if (throws) throw domErr('Element is not connected', 'InvalidStateError'); return false; }
    if (tag(el) === 'dialog' && el.hasAttribute('open') && !showing.get(el)) { if (throws) throw domErr('Dialog element is already open', 'InvalidStateError'); return false; }
    return true;
  }
  function flatParent(n) { return n.assignedSlot || n.parentNode || (n.host && n.nodeType === 11 ? n.host : null); }
  // HTML "topmost popover ancestor" (auto popovers only): the highest showing auto popover that is a flat-tree
  // ancestor of el, or of el's invoker.
  function ancestorIndex(el, invoker) {
    var best = -1;
    function consider(n) {
      for (var c = n; c; c = flatParent(c)) {
        var i = autoStack.indexOf(c);
        if (i > best && c !== el) best = i;
      }
    }
    if (el) consider(flatParent(el));
    if (invoker) consider(invoker);
    return best;
  }
  function hideUntil(index, fireEvents) {
    while (autoStack.length - 1 > index) {
      var top = autoStack[autoStack.length - 1];
      hide(top, fireEvents, false);
      if (autoStack[autoStack.length - 1] === top) autoStack.pop();
    }
  }
  function show(el, invoker, throws) {
    if (!check(el, false, throws)) return;
    var ev = toggleEvent('beforetoggle', 'closed', 'open', true);
    var ok = el.dispatchEvent(ev);
    if (!ok) return;
    if (!check(el, false, throws)) return;
    var auto = popoverState(el) === 'auto';
    if (auto) {
      hideUntil(ancestorIndex(el, invoker), true);
      if (!check(el, false, throws)) return;
    }
    showing.set(el, true);
    if (invoker) invokers.set(el, invoker); else invokers.delete(el);
    if (auto) autoStack.push(el);
    native(el, 'popover');
    if (debug) console.log('[top-layer] show ' + (el.id || tag(el)));
    // Popover focusing steps: an autofocus descendant (else the element itself only if it is focusable).
    try { var af = el.querySelector('[autofocus]'); if (af && typeof af.focus === 'function') af.focus(); } catch (e) {}
    queueToggle(el, 'closed', 'open');
  }
  function hide(el, fireEvents, throws) {
    if (!check(el, true, throws)) return;
    var auto = popoverState(el) === 'auto' || autoStack.indexOf(el) >= 0;
    if (auto) {
      var i = autoStack.indexOf(el);
      if (i >= 0) hideUntil(i, fireEvents);
      if (!showing.get(el)) return;
    }
    if (fireEvents) {
      try { el.dispatchEvent(toggleEvent('beforetoggle', 'open', 'closed', false)); } catch (e) {}
      if (!showing.get(el)) return;
    }
    showing.delete(el);
    invokers.delete(el);
    var k = autoStack.indexOf(el);
    if (k >= 0) autoStack.splice(k, 1);
    native(el, '');
    if (debug) console.log('[top-layer] hide ' + (el.id || tag(el)));
    if (fireEvents) queueToggle(el, 'open', 'closed');
  }
  function wrap(fn) { fn.__hydra = true; return fn; }
  def(HP, 'showPopover', wrap(function showPopover(options) {
    var src = options && typeof options === 'object' ? options.source : undefined;
    show(this, src || null, true);
  }));
  def(HP, 'hidePopover', wrap(function hidePopover() { hide(this, true, true); }));
  def(HP, 'togglePopover', wrap(function togglePopover(options) {
    var force, src;
    if (typeof options === 'boolean') force = options;
    else if (options && typeof options === 'object') { force = options.force; src = options.source; }
    if (showing.get(this) && force !== true) hide(this, true, true);
    else if (!showing.get(this) && force !== false) show(this, src || null, true);
    else check(this, !!showing.get(this), true);
    return !!showing.get(this);
  }));
  accessor(HP, 'popover', function() {
    var s = this.getAttribute('popover');
    if (s === null) return null;
    s = String(s).toLowerCase();
    return (s === '' || s === 'auto') ? 'auto' : 'manual';
  }, function(v) { if (v === null) this.removeAttribute('popover'); else this.setAttribute('popover', String(v)); });
  // popoverTargetElement / popoverTargetAction (HTMLButtonElement and HTMLInputElement, PopoverInvokerElement mixin).
  var explicitTargets = new WeakMap();
  function invokerTarget(btn) {
    if (explicitTargets.has(btn)) { var t = explicitTargets.get(btn); return t && connected(t) ? t : null; }
    var id = btn.getAttribute('popovertarget');
    if (!id) return null;
    var root = btn.getRootNode ? btn.getRootNode() : document;
    var el = root && root.getElementById ? root.getElementById(id) : document.getElementById(id);
    return el || null;
  }
  function targetAction(btn) {
    var a = String(btn.getAttribute('popovertargetaction') || '').toLowerCase();
    return (a === 'show' || a === 'hide') ? a : 'toggle';
  }
  [globalThis.HTMLButtonElement, globalThis.HTMLInputElement].forEach(function(C) {
    if (!C || !C.prototype) return;
    accessor(C.prototype, 'popoverTargetElement', function() {
      var t = invokerTarget(this);
      return t && popoverState(t) !== null ? t : (explicitTargets.has(this) ? explicitTargets.get(this) : (t || null));
    }, function(v) {
      explicitTargets.set(this, v || null);
      if (v === null || v === undefined) this.removeAttribute('popovertarget'); else this.setAttribute('popovertarget', '');
    });
    accessor(C.prototype, 'popoverTargetAction', function() { return targetAction(this); },
             function(v) { this.setAttribute('popovertargetaction', String(v)); });
  });
  // Popover target attribute activation behaviour (HTML §6.12.6): a click on a button / input button.
  function isInvoker(el) {
    var t = tag(el);
    if (t === 'button') {
      var type = String(el.getAttribute('type') || '').toLowerCase();
      if (el.form && type !== 'button' && type !== 'reset') return false;   // a submit button submits instead
      return !el.disabled;
    }
    if (t === 'input') {
      var it = String(el.getAttribute('type') || '').toLowerCase();
      return (it === 'button' || it === 'reset' || it === 'image' || it === 'submit') && !el.disabled && (it === 'button' || it === 'reset' || !el.form);
    }
    return false;
  }
  document.addEventListener('click', function(e) {
    if (e.defaultPrevented) return;
    var path = typeof e.composedPath === 'function' ? e.composedPath() : [];
    var n = path.length ? path[0] : e.target;
    for (var c = n; c && c.nodeType === 1; c = flatParent(c)) {
      if ((tag(c) === 'button' || tag(c) === 'input') && (c.hasAttribute('popovertarget') || explicitTargets.has(c))) {
        if (!isInvoker(c)) return;
        var target = invokerTarget(c);
        if (!target || popoverState(target) === null) return;
        var action = targetAction(c);
        var open = !!showing.get(target);
        if (open && (action === 'toggle' || action === 'hide')) hide(target, true, false);
        else if (!open && (action === 'toggle' || action === 'show')) show(target, c, false);
        return;
      }
    }
  }, false);
  // Light dismiss (HTML "light dismiss open popovers"): a pointerdown and its pointerup outside the topmost auto
  // popover (and its ancestors) hide auto popovers down to the clicked one.
  var downIndex = null;
  function clickedIndex(n) {
    var best = -1;
    for (var c = n; c; c = flatParent(c)) {
      var i = autoStack.indexOf(c);
      if (i > best) best = i;
      if (c.nodeType === 1 && (c.hasAttribute('popovertarget') || explicitTargets.has(c))) {
        var t = invokerTarget(c);
        var j = t ? autoStack.indexOf(t) : -1;
        if (j > best) best = j;
      }
    }
    return best;
  }
  function onDown(e) { downIndex = autoStack.length ? clickedIndex(e.target) : null; }
  function onUp(e) {
    if (downIndex === null || !autoStack.length) { downIndex = null; return; }
    var up = clickedIndex(e.target);
    var idx = downIndex === up ? up : -1;
    downIndex = null;
    if (idx < autoStack.length - 1) hideUntil(idx, true);
  }
  document.addEventListener('pointerdown', onDown, true);
  document.addEventListener('pointerup', onUp, true);
  // Escape: the topmost auto popover, else the topmost modal dialog's cancel.
  document.addEventListener('keydown', function(e) {
    if (e.key !== 'Escape' && e.key !== 'Esc') return;
    if (autoStack.length) { hideUntil(autoStack.length - 2, true); return; }
    var d = modals[modals.length - 1];
    if (d) requestClose(d, undefined);
  }, false);
  // Removing a showing popover / modal from the document leaves the top layer (HTML "removing steps"): checked on
  // each mutation batch.
  try {
    new MutationObserver(function() {
      autoStack.slice().forEach(function(el) { if (!connected(el)) { showing.delete(el); autoStack.splice(autoStack.indexOf(el), 1); native(el, ''); } });
      modals.slice().forEach(function(d) { if (!connected(d) || !d.hasAttribute('open')) { modals.splice(modals.indexOf(d), 1); native(d, ''); } });
    }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ['open', 'popover'] });
  } catch (e) {}
  // <dialog>: showModal joins the top layer; close leaves it.
  var DP = (globalThis.HTMLDialogElement && HTMLDialogElement.prototype) || Object.getPrototypeOf(document.createElement('dialog'));
  function isDialog(el) { return tag(el) === 'dialog'; }
  function closeDialog(d, rv) {
    if (!d.hasAttribute('open')) return;
    var wasModal = modals.indexOf(d) >= 0;
    d.removeAttribute('open');
    if (wasModal) { modals.splice(modals.indexOf(d), 1); native(d, ''); }
    if (rv !== undefined) d.__rnReturnValue = String(rv);
    setTimeout(function() {
      try { d.dispatchEvent(new Event('close')); } catch (e) {}
    }, 0);
  }
  function requestClose(d, rv) {
    if (!d.hasAttribute('open')) return;
    var ok = d.dispatchEvent(new Event('cancel', { cancelable: true }));
    if (ok) closeDialog(d, rv);
  }
  def(DP, 'showModal', wrap(function showModal() {
    if (!isDialog(this)) return;
    if (this.hasAttribute('open') && modals.indexOf(this) >= 0) return;
    if (this.hasAttribute('open')) throw domErr('Dialog element is already open', 'InvalidStateError');
    if (!connected(this)) throw domErr('Element is not connected', 'InvalidStateError');
    if (showing.get(this)) throw domErr('Element is already shown as a popover', 'InvalidStateError');
    this.setAttribute('open', '');
    modals.push(this);
    native(this, 'modal');
    hideUntil(-1, true);
    // Dialog focusing steps: the autofocus descendant, else the first focusable one.
    try {
      var f = this.querySelector('[autofocus]') || this.querySelector('button, input:not([type=hidden]), select, textarea, a[href], [tabindex]');
      if (f && typeof f.focus === 'function') f.focus();
    } catch (e) {}
  }));
  def(DP, 'close', wrap(function close(rv) { if (isDialog(this)) closeDialog(this, rv); }));
  def(DP, 'requestClose', wrap(function requestClose_(rv) { if (isDialog(this)) requestClose(this, rv); }));
  // Just's selector engine has no :popover-open / :modal (SyntaxError): selector strings that name them are read
  // as the host attribute test the style engine uses.
  var reSel = /:(popover-open|modal)(?![\w-])/g;
  function mapSel(sel) {
    if (typeof sel !== 'string' || sel.indexOf(':') < 0 || !reSel.test(sel)) return sel;
    reSel.lastIndex = 0;
    return sel.replace(reSel, function(_, k) { return '[__toplayer^="' + (k === 'modal' ? 'modal' : 'popover') + '"]'; });
  }
  function patchSel(proto, names) {
    if (!proto) return;
    names.forEach(function(n) {
      var orig = proto[n];
      if (typeof orig !== 'function' || orig.__hydraSel) return;
      var f = function(sel) { var a = Array.prototype.slice.call(arguments); a[0] = mapSel(sel); return orig.apply(this, a); };
      try { Object.defineProperty(f, 'name', { value: n }); Object.defineProperty(f, 'length', { value: orig.length }); } catch (e) {}
      f.__hydraSel = true;
      def(proto, n, f);
    });
  }
  patchSel(globalThis.Element && Element.prototype, ['matches', 'closest', 'webkitMatchesSelector', 'querySelector', 'querySelectorAll']);
  patchSel(globalThis.Document && Document.prototype, ['querySelector', 'querySelectorAll']);
  patchSel(globalThis.DocumentFragment && DocumentFragment.prototype, ['querySelector', 'querySelectorAll']);
  // A tap on a modal's ::backdrop targets the dialog (the backdrop's hit region names it).
})();
"""#
}
