import Foundation
import CoreGraphics
#if canImport(UIKit) && !os(watchOS)
import Just
#endif

// MARK: - a social site parity with the browser app
//
// Fixes the browser app made in its audit an earlier build that live in the browser's orchestrator (`PageEngine`), so
// HydraDOM's own pages (HydraStreamPage / HydraPage: a browser app) never got them. Each port keeps the browser app's
// code and names the function it came from. Debug: `HYDRADOM_IGFB_DEBUG=1` prints `[HydraHostHydraIGFB]` lines.

nonisolated enum HydraPressables {
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_IGFB_DEBUG"] == "1"

    static func log(_ s: @autoclosure () -> String) {
        if debug { print("[HydraHostHydraIGFB] " + s()) }
    }

    /// `HYDRADOM_TEXTAREA_SCROLL_HEIGHT_LEGACY=1`: a `<textarea>`'s scrollHeight is its padding box (old), so an
    /// autosizer that shrinks `style.height` while `offsetHeight >= scrollHeight` never stops.
    static let textareaScrollHeightLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_TEXTAREA_SCROLL_HEIGHT_LEGACY"] == "1"
        if on { print("[HydraHostHydraIGFB] textarea scrollHeight = its box (HYDRADOM_TEXTAREA_SCROLL_HEIGHT_LEGACY=1)") }
        return on
    }()

    /// Audit F3: a textarea's scrollHeight is its text's height (`CSSOMViewGeometry.textControlContentHeight`). the
    /// browser app installs the measurer when it creates a page's script engine; HydraDOM pages call this before their
    /// scripts start. Idempotent, process-wide (as in the browser app).
    static func installTextControlMeasure() {
        _ = installedTextControlMeasure
    }

    private static let installedTextControlMeasure: Bool = {
        guard !textareaScrollHeightLegacy, CSSOMViewGeometry.textControlContentHeight == nil else { return false }
        let measurer: any TextMeasurer = CoreTextMeasurer()
        CSSOMViewGeometry.textControlContentHeight = { node, style, width in
            // The control's current value (the form-state overlay answers "value"), else its text.
            let value = node.attributes["value"] ?? node.textDescendants
            let one = measurer.measureText("X", style: style, maxWidth: .greatestFiniteMagnitude).height
            let lineHeight = style.lineHeight ?? one
            guard !value.isEmpty, one > 0 else { return lineHeight }
            var text = value
            if text.hasSuffix("\n") { text += " " }   // a trailing newline starts a line
            let h = measurer.measureText(text, style: style, maxWidth: max(1, width)).height
            let height = CGFloat(max(1, (h / one).rounded())) * lineHeight
            log("textarea scrollHeight content \(Int(height)) (\(value.count) chars, width \(Int(width)))")
            return height
        }
        log("textarea scrollHeight measurer installed")
        return true
    }()
}

#if canImport(UIKit) && !os(watchOS)
extension HydraPressables {
    /// `HYDRADOM_ELEMENT_FROM_POINT_LEGACY=1`: `document.elementFromPoint` / `elementsFromPoint` answer null / [] on
    /// stream pages (old). a social site's pressables (a social site Log in, like, save, nav tabs) check that the
    /// release point is still on them, so every tap was dropped.
    static let elementFromPointLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_ELEMENT_FROM_POINT_LEGACY"] == "1"
        if on { print("[HydraHostHydraIGFB] elementFromPoint answers null (HYDRADOM_ELEMENT_FROM_POINT_LEGACY=1)") }
        return on
    }()

    /// An earlier build (HydraDOM elementFromPoint) + ScriptEngine's `ctx.documentHitTest`: the page's hit test is the
    /// painter's `HydraRenderView.elementsFromPoint` (main, through `CSSOMViewGeometry.hitTestProvider`) after the
    /// published layout is adopted and a script change laid out. Page thread, once the runtime exists.
    static func installHitTest(_ ctx: JustContext, core: HydraScriptCore, view: @escaping @MainActor () -> HydraRenderView?) {
        guard !elementFromPointLegacy else { return }
        core.geometry.hitTestProvider = { point in view()?.elementsFromPoint(viewportPoint: point) ?? [] }
        ctx.documentHitTest = { [weak core] x, y in
            guard let core, !core.abort.isRetired else { return nil }
            core.prepareRead()
            let hits = JeffJSHostActor.assumeIsolated { core.geometry.hitTestElements(x: x, y: y) }
            log("elementFromPoint(\(Int(x)), \(Int(y))) -> \(hits?.first?.tagName ?? "nil") (\(hits?.count ?? -1))")
            return hits?.map { $0.host }
        }
    }

    /// `HYDRADOM_VIDEO_QUALITY_LEGACY=1`: no `getVideoPlaybackQuality` / `requestVideoFrameCallback` on Just pages
    /// (old). a social site's player calls both while a video plays; without them a social site shows "trouble playing
    /// this video".
    static let videoQualityLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_VIDEO_QUALITY_LEGACY"] == "1"
        if on { print("[HydraHostHydraIGFB] no getVideoPlaybackQuality / requestVideoFrameCallback (HYDRADOM_VIDEO_QUALITY_LEGACY=1)") }
        return on
    }()

    /// An earlier build (ScriptEngine's media polyfill: `getVideoPlaybackQuality`, `requestVideoFrameCallback`,
    /// `cancelVideoFrameCallback`), same code over Just's HTMLVideoElement. Frame counts: the browser app asks the
    /// player (`MediaElementController.playbackQuality`: access-log drops, media time x the track's nominal rate, 30
    /// when the asset has no tracks yet); here media time x 30 and no drops (Just's media transport has no quality op).
    /// Only where Just has none. Page thread, once per page.
    static func installVideoShim(_ ctx: JustContext) {
        guard !videoQualityLegacy else { return }
        let v = ctx.eval(source: videoShim, filename: "<hydra-video-quality>")
        if v.isException || ctx.hasException {
            let e = ctx.takeException()
            log("video quality shim threw")
            ctx.release(e)
        } else {
            ctx.release(v)
            log("video quality shim installed")
        }
    }

    static let videoShim = """
    (function(){
      var V = typeof HTMLVideoElement === 'function' ? HTMLVideoElement.prototype : null;
      if (!V) return;
      function hidden(o, k, v) { try { Object.defineProperty(o, k, { value: v, writable: true, configurable: true, enumerable: false }); } catch (e) { o[k] = v; } return v; }
      function method(name, fn) {
        if (typeof V[name] === 'function') return;
        Object.defineProperty(fn, 'name', { value: name });
        Object.defineProperty(V, name, { value: fn, writable: true, configurable: true, enumerable: true });
      }
      method('getVideoPlaybackQuality', function () {
        var t = Number(this.currentTime) || 0, total = isFinite(t) ? Math.round(t * 30) : 0, dropped = 0;
        var VPQ = window.VideoPlaybackQuality;
        var o = (typeof VPQ === 'function' && VPQ.prototype) ? Object.create(VPQ.prototype) : {};
        var vals = { creationTime: (window.performance && performance.now) ? performance.now() : Date.now(),
                     totalVideoFrames: total, droppedVideoFrames: dropped, corruptedVideoFrames: 0 };
        for (var k in vals) {
          try { Object.defineProperty(o, k, { value: vals[k], enumerable: true, configurable: true }); } catch (e) { o[k] = vals[k]; }
        }
        return o;
      });
      method('requestVideoFrameCallback', function (cb) {
        if (typeof cb !== 'function') throw new TypeError("Argument 1 ('callback') to HTMLVideoElement.requestVideoFrameCallback must be a function");
        var el = this, list = el.__rnVFC || hidden(el, '__rnVFC', {}), id = (window.__rnVFCNext = (window.__rnVFCNext || 0) + 1);
        var last = el.__rnVFCTime;
        list[id] = true;
        function tick(now) {
          if (!list[id]) return;
          var t = Number(el.currentTime) || 0;
          if (t === last && !el.paused) { requestAnimationFrame(tick); return; }
          if (el.paused && (Number(el.readyState) || 0) < 2) { requestAnimationFrame(tick); return; }
          delete list[id];
          hidden(el, '__rnVFCTime', t);
          hidden(el, '__rnVFCFrames', (el.__rnVFCFrames || 0) + 1);
          try {
            cb.call(el, now, { presentationTime: now, expectedDisplayTime: now, width: el.videoWidth, height: el.videoHeight,
                               mediaTime: t, presentedFrames: el.__rnVFCFrames, processingDuration: 0 });
          } catch (e) { setTimeout(function () { throw e; }, 0); }
        }
        requestAnimationFrame(tick);
        return id;
      });
      method('cancelVideoFrameCallback', function (id) {
        if (this.__rnVFC) delete this.__rnVFC[id];
      });
    })();
    """
}
#endif
