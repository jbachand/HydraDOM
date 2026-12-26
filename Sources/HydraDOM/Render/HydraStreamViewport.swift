#if canImport(UIKit) && !os(watchOS)
import Just
import SwiftUI
import UIKit

// MARK: - Viewport parity for URL stream pages (a browser app, 2026-12-25)
//
// Ports of the browser's viewport behaviour (`PageEngine` / `RenderPageView`) to `HydraStreamPage`:
//
// Keyboard and the visual viewport (the browser's 2026-10-07 fix, `KeyboardViewport.swift`): Safari keeps the
// LAYOUT viewport when the software keyboard shows (`innerHeight`, `vh`, `@media (height)` unchanged, no relayout, no
// `resize` at window); only `visualViewport.height` shrinks, the page can scroll until its last line is above the
// keyboard, and the focused control is revealed (WebKit's `_zoomToFocusRect`). Before this the stream view's
// `GeometryReader` shrank with the keyboard: a relayout, a window `resize`, media queries flipping, fixed bottom bars
// jumping above the keyboard. Now `HydraStreamView` ignores the keyboard's safe area, focus goes to
// `KeyboardViewport.shared`, and `keyboardViewportDidChange` below gives the scroll view the keyboard as a bottom margin,
// tells Just's visual viewport (`JustContext.configureVisualViewport(bottomInset:)`) and reveals the control.
// `HYDRADOM_STREAM_KEYBOARD_LEGACY=1` = the old behaviour (the keyboard resizes the page). Debug: `HYDRADOM_KEYBOARD_DEBUG=1`.
@MainActor
enum HydraStreamViewport {
    nonisolated static let keyboardLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_KEYBOARD_LEGACY"] == "1" || KeyboardViewport.legacy
        if on { print("[HydraStream] the software keyboard resizes the page (HYDRADOM_STREAM_KEYBOARD_LEGACY=1)") }
        return on
    }()

    nonisolated static let profileLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_DEVICE_PROFILE_LEGACY"] == "1"
        if on { print("[HydraStream] scripts see the screen as the first viewport and Just's navigator defaults (HYDRADOM_STREAM_DEVICE_PROFILE_LEGACY=1)") }
        return on
    }()
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_VIEWPORT_DEBUG"] == "1"

    /// The last URL page's view size (the page area under the browser's bar): the next page's scripts see it before
    /// their own view's first size arrives, as the browser's `RenderPageView` knows its page area before a load.
    static var lastPageSize: CGSize = .zero

    /// Device traits as `ScriptEngine.initializeJust` sets them (DeviceProfile, as WKWebView answers): `screen.*` /
    /// `availWidth/Height` are the device's, not the viewport's; `navigator.platform`, `maxTouchPoints`,
    /// `hardwareConcurrency`, `languages`. A browser page's first viewport is the last page area (not the whole screen,
    /// which made `innerHeight` 874 for the first scripts and then a `resize` to the real ~730).
    /// `HYDRADOM_STREAM_DEVICE_PROFILE_LEGACY=1` = old (screen = viewport = the screen, Just's navigator defaults).
    static func configure(_ config: inout JustPageHost.Config, knownSize: CGSize, browsing: Bool) {
        guard !profileLegacy else { return }
        let device = DeviceProfile.active
        config.platform = device.platform
        config.maxTouchPoints = device.maxTouchPoints
        config.hardwareConcurrency = device.hardwareConcurrency
        config.screenWidth = device.screenWidth
        config.screenHeight = device.screenHeight
        config.availWidth = device.availWidth
        config.availHeight = device.availHeight
        config.languages = Locale.preferredLanguages.isEmpty ? ["en-US"] : Locale.preferredLanguages
        let size = knownSize.width > 0 ? knownSize : (browsing ? lastPageSize : .zero)
        if size.width > 0, size.height > 0 {
            config.viewportWidth = Double(size.width)
            config.viewportHeight = Double(size.height)
        }
        if debug {
            print("[HydraViewport] boot viewport \(Int(config.viewportWidth))x\(Int(config.viewportHeight)) screen \(device.screenWidth)x\(device.screenHeight) "
                  + "avail \(device.availWidth)x\(device.availHeight) dpr \(config.devicePixelRatio) platform \(device.platform)")
        }
    }

    nonisolated static let dialogLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_DIALOG_LEGACY"] == "1"
        if on { print("[HydraStream] no HTMLDialogElement show / showModal / close / open on Just (HYDRADOM_STREAM_DIALOG_LEGACY=1)") }
        return on
    }()

    /// HTMLDialogElement: Just has no `show` / `showModal` / `close` / `open` /
    /// `returnValue`, so a modal's open call or its X button threw "not a function". The `open` content attribute is
    /// the state (the UA sheet hides `dialog:not([open])`); `close` fires its event as a task. No top layer (as in the
    /// browser): `showModal` opens in place.
    nonisolated static let dialogShim = """
  (function() {
    var protos = [];
    function add(o) { if (o && (typeof o === 'object' || typeof o === 'function') && protos.indexOf(o) < 0) protos.push(o); }
    try { add(Object.getPrototypeOf(document.createElement('dialog'))); } catch (e) {}
    try { add(window.HTMLDialogElement && window.HTMLDialogElement.prototype); } catch (e) {}
    try { add(window.HTMLElement && window.HTMLElement.prototype); } catch (e) {}
    function isTag(el, t) { return !!(el && el.tagName && String(el.tagName).toLowerCase() === t); }
    function setOpen(el, on) {
      if (on) { if (!el.hasAttribute('open')) el.setAttribute('open', ''); }
      else if (el.hasAttribute('open')) el.removeAttribute('open');
    }
    for (var i = 0; i < protos.length; i++) {
      var p = protos[i];
      try {
        if (typeof p.show !== 'function') {
          Object.defineProperty(p, 'show', { configurable: true, writable: true, value: function() { if (isTag(this, 'dialog')) setOpen(this, true); } });
        }
        if (typeof p.showModal !== 'function') {
          Object.defineProperty(p, 'showModal', { configurable: true, writable: true, value: function() { if (isTag(this, 'dialog')) setOpen(this, true); } });
        }
        if (typeof p.close !== 'function') {
          Object.defineProperty(p, 'close', { configurable: true, writable: true, value: function(rv) {
            if (!isTag(this, 'dialog') || !this.hasAttribute('open')) return;
            setOpen(this, false);
            if (rv !== undefined) this.__rnReturnValue = String(rv);
            var self = this;
            setTimeout(function() {
              try { self.dispatchEvent(new Event('close')); } catch (e) {}
              try { if (typeof self.onclose === 'function') self.onclose(new Event('close')); } catch (e2) {}
            }, 0);
          } });
        }
        if (!Object.getOwnPropertyDescriptor(p, 'returnValue')) {
          Object.defineProperty(p, 'returnValue', { configurable: true,
            get: function() { return this.__rnReturnValue || ''; },
            set: function(v) { this.__rnReturnValue = String(v); } });
        }
        if (!Object.getOwnPropertyDescriptor(p, 'open')) {
          Object.defineProperty(p, 'open', { configurable: true,
            get: function() { return (isTag(this, 'dialog') || isTag(this, 'details')) ? this.hasAttribute('open') : this.__rnOpen; },
            set: function(v) {
              if (isTag(this, 'dialog') || isTag(this, 'details')) setOpen(this, !!v); else this.__rnOpen = v;
            } });
        }
      } catch (e) {}
    }
  })();
"""

    nonisolated static let orientationLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_ORIENTATION_LEGACY"] == "1"
        if on { print("[HydraStream] no screen.orientation on Just (HYDRADOM_STREAM_ORIENTATION_LEGACY=1)") }
        return on
    }()

    /// The browser's Screen Orientation shim (`ScriptEngine` dynamic polyfill; WebKit iOS 16.4+, portrait device):
    /// Just's `screen` has no `orientation`, so `screen.orientation.type` threw. Kept when Just grows its own.
    nonisolated static let orientationShim = """
(function() {
  if (typeof screen === 'undefined' || (screen.orientation && typeof screen.orientation === 'object')) return;
  var o = { angle: 0, type: 'portrait-primary', onchange: null,
        lock: function lock() { return Promise.reject(new DOMException('Screen orientation locking is not supported', 'NotSupportedError')); },
        unlock: function unlock() {},
        addEventListener: function addEventListener() {}, removeEventListener: function removeEventListener() {},
        dispatchEvent: function dispatchEvent() { return true; } };
  try { if (typeof Symbol === 'function' && Symbol.toStringTag) Object.defineProperty(o, Symbol.toStringTag, { value: 'ScreenOrientation', configurable: true }); } catch (e) {}
  try { Object.defineProperty(screen, 'orientation', { value: o, configurable: true, enumerable: true }); } catch (e) { try { screen.orientation = o; } catch (e2) {} }
})();
"""

    /// Page thread, before the page's first script: the browser's page shims a Just page lacks (browser pages only).
    nonisolated static func installPageShims(_ page: JustPageHost) {
        guard let ctx = page.context else { return }
        var shims: [(String, String)] = []
        if !dialogLegacy { shims.append(("dialog", dialogShim)) }
        if !orientationLegacy { shims.append(("orientation", orientationShim)) }
        for (name, source) in shims {
            let v = ctx.eval(source: source, filename: "<hydra-\(name)>")
            if v.isException || ctx.hasException {
                let e = ctx.takeException()
                if debug { print("[HydraViewport] \(name) shim threw") }
                ctx.release(e)
            } else {
                ctx.release(v)
                if debug { print("[HydraViewport] \(name) shim installed") }
            }
        }
    }

    nonisolated static let innerSizeLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_INNER_SIZE_LEGACY"] == "1"
        if on { print("[HydraStream] innerWidth / innerHeight truncate the view size (HYDRADOM_STREAM_INNER_SIZE_LEGACY=1)") }
        return on
    }()

    /// `innerWidth` / `innerHeight` for a view size: rounded as layout rounds the root's `clientWidth` /
    /// `clientHeight` (WebKit answers the same integer for both). Truncated, a 593.67 pt page area read
    /// `innerHeight` 593 against `clientHeight` 594, and full-height layouts sized from `innerHeight` were short a line.
    /// `HYDRADOM_STREAM_INNER_SIZE_LEGACY=1` = truncated (old).
    static func innerSize(_ size: CGSize) -> (Int, Int) {
        if innerSizeLegacy { return (Int(size.width), Int(size.height)) }
        return (Int(size.width.rounded()), Int(size.height.rounded()))
    }

    nonisolated static let readFlushLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_READ_FLUSH_LEGACY"] == "1"
        if on { print("[HydraStream] layout reads before the first frame / after parsed content answer the old layout (HYDRADOM_STREAM_READ_FLUSH_LEGACY=1)") }
        return on
    }()

    /// The page area a new browser page starts with, before its view reports a size: the last URL page's area, else
    /// the key window's safe area (the browser's bar is not known here; the view's first size corrects it with a
    /// `resize`, as before). nil with `HYDRADOM_STREAM_READ_FLUSH_LEGACY=1` or `HYDRADOM_STREAM_DEVICE_PROFILE_LEGACY=1`.
    static func initialPageSize() -> CGSize? {
        guard !readFlushLegacy, !profileLegacy else { return nil }
        if lastPageSize.width > 0, lastPageSize.height > 0 { return lastPageSize }
        guard let w = KeyboardViewport.keyWindow else { return nil }
        var insets = w.safeAreaInsets
        if viewportFillsBottomSafeArea { insets.bottom = 0 }   // the page area runs under the home indicator
        let area = w.bounds.inset(by: insets).size
        return area.width > 0 && area.height > 0 ? area : nil
    }

    /// The page's `HydraRenderView` on screen (one URL page owns the screen's scroll at a time).
    static func renderView(in window: UIWindow?) -> HydraRenderView? {
        guard let window else { return nil }
        var stack: [UIView] = [window]
        while let v = stack.popLast() {
            if let r = v as? HydraRenderView, r.window != nil, RenderScrollGeometry.hostingScrollView(of: r) != nil { return r }
            stack.append(contentsOf: v.subviews)
        }
        return nil
    }

    /// Scrolls the visible area's top to document y (CSS px); `PageEngine.scrollRenderView`.
    @discardableResult
    static func scroll(_ renderView: UIView, toDocumentY y: CGFloat) -> CGFloat {
        guard let scrollView = RenderScrollGeometry.hostingScrollView(of: renderView) else { return 0 }
        let currentTop = RenderScrollGeometry.visibleDocumentTop(of: renderView, in: scrollView)
        var offset = scrollView.contentOffset
        offset.y += (y - currentTop) * RenderScrollGeometry.pointsPerCSSPixel(of: renderView, in: scrollView)
        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        offset.y = min(max(offset.y, minY), maxY)
        scrollView.setContentOffset(offset, animated: false)
        scrollView.layoutIfNeeded()
        return offset.y
    }
}

extension HydraStreamPage: KeyboardViewportPage {
    /// `PageEngine.keyboardViewportDidChange` for a stream page.
    func keyboardViewportDidChange() {
        guard !HydraStreamViewport.keyboardLegacy, ownsScroll, let f = frame,
              let renderView = HydraStreamViewport.renderView(in: KeyboardViewport.keyWindow),
              let scrollView = RenderScrollGeometry.hostingScrollView(of: renderView) else { return }
        let kb = KeyboardViewport.shared
        let layoutHeight = CGFloat(f.viewport.height)
        let scale = RenderScrollGeometry.pointsPerCSSPixel(of: renderView, in: scrollView)
        let overlap = kb.pageOverlap(of: scrollView, layoutHeight: layoutHeight * scale)
        let wasInset = kb.currentInset
        kb.setScrollInset(overlap)
        let insetCSS = Double(min(max(0, overlap / max(scale, 0.01)), layoutHeight))
        core.onPage { page in
            guard let ctx = page.context else { return }
            ctx.configureVisualViewport(bottomInset: insetCSS, offsetLeft: 0, offsetTop: 0, scale: 1, zoom: 1)
            if ctx.reportVisualViewportChanges() { page.finishHostTask() }
        }
        if overlap < 0.5, wasInset >= 0.5 {
            // The keyboard went away: the visible area may sit past the end of the page; it snaps back, as Safari's.
            let maxY = max(-scrollView.adjustedContentInset.top,
                           scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            if scrollView.contentOffset.y > maxY + 0.5 {
                scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: maxY), animated: false)
            }
        }
        if insetCSS > 0, let node = kb.pageEditingNode, let rect = f.rects[node.id], rect.height > 0 || rect.width > 0,
           !f.hints.fixedNodeIDs.contains(node.id) {
            // WebKit `_zoomToFocusRect`: a control fully inside the visible part stays; otherwise it is centred in it.
            let top = RenderScrollGeometry.visibleDocumentTop(of: renderView, in: scrollView)
            let visibleHeight = max(1, layoutHeight - CGFloat(insetCSS))
            if rect.minY < top || rect.maxY > top + visibleHeight {
                revealAboveKeyboard(documentY: max(0, rect.midY - visibleHeight / 2), attempts: 6)
            }
        }
        if KeyboardViewport.debug {
            print("[Keyboard] stream page overlap=\(Int(overlap))pt inset=\(Int(insetCSS))px layout=\(Int(f.viewport.width))x\(Int(f.viewport.height)) "
                  + "focused=\(kb.pageEditingNode != nil) content=\(Int(scrollView.contentSize.height)) offset=\(Int(scrollView.contentOffset.y))")
        }
    }

    /// Scrolls once SwiftUI has applied the keyboard's margin (a layout pass after `pageScrollInset` changed; until
    /// then the scroll view clamps short of the target), retrying for a few frames (`PageEngine.revealAboveKeyboard`).
    private func revealAboveKeyboard(documentY: CGFloat, attempts: Int) {
        guard let renderView = HydraStreamViewport.renderView(in: KeyboardViewport.keyWindow) else { return }
        let applied = HydraStreamViewport.scroll(renderView, toDocumentY: documentY)
        guard attempts > 1, let sv = RenderScrollGeometry.hostingScrollView(of: renderView) else { return }
        let reached = RenderScrollGeometry.visibleDocumentTop(of: renderView, in: sv)
        if abs(reached - documentY) >= 1, applied.isFinite {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.034) { [weak self] in
                self?.revealAboveKeyboard(documentY: documentY, attempts: attempts - 1)
            }
        }
    }

    /// A page control took or lost the keyboard (`PageEngine.handleRendererFocusChange`'s keyboard part).
    func keyboardFocusDidChange(_ node: HNode, focused: Bool) {
        guard !HydraStreamViewport.keyboardLegacy, ownsScroll else { return }
        let kb = KeyboardViewport.shared
        if focused { kb.pageHost = self }
        kb.pageFocusDidChange(node, focused: focused)
    }
}

extension HydraStreamViewport {
    /// A URL page's layout viewport runs to the bottom of the screen, under the home indicator, as Mobile Safari's does
    /// with its toolbars collapsed (`innerHeight`, `100vh`, `position: fixed; bottom: 0`), when the host has no bottom
    /// chrome and the page paints under that strip anyway (`HydraRenderView.packageHostsCoverBottomSafeArea`). Before,
    /// the viewport stopped at the safe area while the page painted on below it: a social site's fixed tab bar sat a
    /// home indicator's height above the bottom with the feed showing underneath.
    /// `HYDRADOM_STREAM_BOTTOM_SAFE_AREA_LEGACY=1` = the viewport stops at the bottom safe area (old).
    static let bottomSafeAreaLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_BOTTOM_SAFE_AREA_LEGACY"] == "1"
        if on { print("[HydraViewport] URL pages: layout viewport stops above the bottom safe area (HYDRADOM_STREAM_BOTTOM_SAFE_AREA_LEGACY=1)") }
        return on
    }()
    static var viewportFillsBottomSafeArea: Bool { !bottomSafeAreaLegacy && HydraRenderView.packageHostsCoverBottomSafeArea }
}

extension HydraStreamViewport {
    /// A new page size (or colour scheme) restyles the whole page, as `PageEngine`'s resize does. The pipeline's sheet
    /// delta used to answer the reset sheet signature with "0 rules changed" and skip the cascade: a stream page kept
    /// the provisional first size for `vh` / `svh` / `lvh` / `dvh` / `vmin` / `-webkit-fill-available` (100vh 678
    /// against innerHeight 628 on the iPhone Duo sim, the browser bar's height too tall) and for `@media (width /
    /// height / orientation / prefers-color-scheme)` rules, until a sheet changed. `HYDRADOM_VIEWPORT_RESTYLE_LEGACY=1`
    /// = the delta may skip it (old).
    nonisolated static let viewportRestyleLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_VIEWPORT_RESTYLE_LEGACY"] == "1"
        if on { print("[HydraViewport] a resize / colour-scheme change may skip the full cascade (HYDRADOM_VIEWPORT_RESTYLE_LEGACY=1)") }
        return on
    }()
}

extension View {
    /// A URL stream page's layout viewport takes the bottom safe area (`HydraStreamViewport.viewportFillsBottomSafeArea`).
    @ViewBuilder
    func streamPageFillsBottomSafeArea(_ on: Bool) -> some View {
        if on && HydraStreamViewport.viewportFillsBottomSafeArea {
            ignoresSafeArea(.container, edges: .bottom)
        } else {
            self
        }
    }

    /// A URL stream page keeps its layout viewport when the keyboard shows and scrolls on above it.
    @ViewBuilder
    func streamPageIgnoresKeyboard(_ on: Bool) -> some View {
        if on && !HydraStreamViewport.keyboardLegacy {
            browserIgnoresKeyboard().keyboardScrollMargin()
        } else {
            self
        }
    }
}
#endif
