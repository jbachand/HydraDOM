//
//  HydraStreamSafeArea.swift `env(safe-area-inset-*)` for URL stream pages (a browser app / the package's browser
//  host).
//
//  `CSSValueParser.safeAreaInsets` is what the cascade substitutes, and nothing set it, so every page read 0 (a fixed
//  bottom bar with `padding-bottom: env(safe-area-inset-bottom)` put its buttons under the home indicator once the page
//  area ran under it, an earlier build).
//
//  Main measures the page area against the window (`HydraStreamPage.updateSafeArea(frameInWindow:)`, from the stream
//  view's geometry: appear, resize, rotation); the pipeline reads the document's `viewport-fit` before each cascade
//  and, when the effective insets change, sets `CSSValueParser.safeAreaInsets` and restyles in full (the cascade
//  resolves `env()` to px). Only a page that owns the screen's scroll (one at a time) writes the static; the browser
//  app's own pages never do (it keeps 0, its page area stays inside the safe area).
//
//  `HYDRADOM_SAFE_AREA_ENV_LEGACY=1` = insets stay 0 (old); `HYDRADOM_VIEWPORT_DEBUG=1` prints `[HydraSafeArea] …`.
//

import SwiftUI
import UIKit

extension HydraStreamViewport {
    nonisolated static let safeAreaEnvLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SAFE_AREA_ENV_LEGACY"] == "1"
        if on { print("[HydraSafeArea] env(safe-area-inset-*) stays 0 on stream pages (HYDRADOM_SAFE_AREA_ENV_LEGACY=1)") }
        return on
    }()

    /// How far `frame` (window coordinates, points = CSS px at device width) runs under each unsafe edge of `window`.
    static func unsafeOverlap(of frame: CGRect, in window: UIWindow) -> CSSEdgeInsets {
        let b = window.bounds, s = window.safeAreaInsets
        func clean(_ v: CGFloat) -> CGFloat { max(0, (v * 2).rounded() / 2) }   // no sub-half-point noise
        return CSSEdgeInsets(top: clean(s.top - (frame.minY - b.minY)),
                             right: clean(frame.maxX - (b.maxX - s.right)),
                             bottom: clean(frame.maxY - (b.maxY - s.bottom)),
                             left: clean(s.left - (frame.minX - b.minX)))
    }

    /// The page area's insets before the view reports its frame: it starts below the browser's bar and, when the
    /// page runs under the home indicator, reaches the screen's bottom.
    static func initialSafeArea() -> CSSEdgeInsets {
        guard let w = KeyboardViewport.keyWindow else { return CSSEdgeInsets() }
        return CSSEdgeInsets(top: 0, right: 0, bottom: viewportFillsBottomSafeArea ? w.safeAreaInsets.bottom : 0, left: 0)
    }

    /// Whether the document's (last) `<meta name="viewport">` in `<head>` says `viewport-fit=cover`.
    nonisolated static func viewportFitCover(_ document: HNode) -> Bool {
        var cover = false
        for html in document.children where html.nodeType == .element && html.tagName == "html" {
            for head in html.children where head.tagName == "head" {
                for meta in head.children where meta.tagName == "meta" {
                    guard meta.attributeValue("name")?.lowercased() == "viewport",
                          let content = meta.attributeValue("content")?.lowercased() else { continue }
                    cover = false
                    for item in content.split(whereSeparator: { $0 == "," || $0 == ";" }) {
                        let kv = item.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        if kv.count == 2, kv[0] == "viewport-fit" { cover = kv[1] == "cover" }
                    }
                }
            }
        }
        return cover
    }
}

extension HydraStreamPage {
    /// The stream view's frame in the window (appear, size change, rotation): its overlap with the unsafe edges.
    func updateSafeArea(frameInWindow frame: CGRect) {
        guard ownsScroll, !HydraStreamViewport.safeAreaEnvLegacy, frame.width > 0,
              let window = KeyboardViewport.keyWindow else { return }
        let raw = HydraStreamViewport.unsafeOverlap(of: frame, in: window)
        if HydraStreamViewport.debug {
            print("[HydraSafeArea] page frame \(frame) window insets \(window.safeAreaInsets) -> raw t\(raw.top) r\(raw.right) b\(raw.bottom) l\(raw.left)")
        }
        let pipe = pipe
        pipe.onPipe { pipe.setRawSafeArea(raw) }
        markDirtyForSafeArea()
    }

    /// The first size of a URL page: insets from the window until the view reports its frame.
    func seedSafeArea() {
        guard !HydraStreamViewport.safeAreaEnvLegacy else { return }
        let raw = HydraStreamViewport.initialSafeArea()
        let pipe = pipe
        pipe.onPipe { pipe.setRawSafeArea(raw, seed: true) }
    }
}

extension HydraStreamPipeline {
    /// The effective insets for this render; true when they differ from what the cascade used (restyle in full).
    nonisolated func applySafeAreaInsets() -> Bool {
        guard let raw = rawSafeArea, !HydraStreamViewport.safeAreaEnvLegacy else { return false }
        let cover = document.withReadBatch { HydraStreamViewport.viewportFitCover(document) }
        let effective = cover ? raw : CSSEdgeInsets()
        guard effective != CSSValueParser.safeAreaInsets else { return false }
        if HydraStreamViewport.debug {
            print("[HydraSafeArea] env(safe-area-inset-*) t\(effective.top) r\(effective.right) b\(effective.bottom) l\(effective.left) (viewport-fit=\(cover ? "cover" : "auto")): full cascade")
        }
        CSSValueParser.safeAreaInsets = effective
        return true
    }
}

extension View {
    /// Reports a URL stream page's frame in the window to `HydraStreamPage.updateSafeArea`.
    @ViewBuilder
    func streamPageSafeArea(_ page: HydraStreamPage, _ geo: GeometryProxy) -> some View {
        if page.ownsScroll && !HydraStreamViewport.safeAreaEnvLegacy {
            let frame = geo.frame(in: .global)
            onAppear { page.updateSafeArea(frameInWindow: frame) }
                .onChange(of: frame) { _, f in page.updateSafeArea(frameInWindow: f) }
        } else {
            self
        }
    }
}
