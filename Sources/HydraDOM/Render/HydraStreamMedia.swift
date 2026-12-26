#if canImport(UIKit) && !os(watchOS)
import Foundation

// MARK: - Media elements start their resource selection on stream pages (2026-12-25, a browser app parity)
//
// ScriptEngine's load (the browser app) calls `MediaElementCenter.documentScriptsDidRun(root:)` once the
// parser-inserted classic scripts ran: from then on `noteConnected` may start resource selection (their
// `loadedmetadata` / `canplay` listeners exist), and every `<video>` / `<audio>` already in the document starts it, in
// document order. Stream pages never called it, so `scriptsReady` stayed false: no media element of the page ever
// fetched its source (autoplay videos stayed empty holes, `<audio controls>` never loaded). Here: the page thread lists
// the media elements (no tree walk on main), then main runs the same step for them
// (`documentScriptsDidRun(root:media:)`).
//   HYDRADOM_STREAM_MEDIA_READY_LEGACY=1   never marked ready (old)
//   HYDRADOM_STREAM_MEDIA_DEBUG=1          `[HydraStreamMedia]` line per page

enum HydraStreamMedia {
    nonisolated static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_MEDIA_READY_LEGACY"] == "1"
        if on { print("[HydraStreamMedia] stream pages never start media resource selection (HYDRADOM_STREAM_MEDIA_READY_LEGACY=1)") }
        return on
    }()
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_MEDIA_DEBUG"] == "1"

    /// Page thread, after the parser-inserted scripts ran (before DOMContentLoaded, as ScriptEngine).
    nonisolated static func scriptsDidRun(document: HNode, token: AbortToken) {
        guard !legacy else { return }
        var media: [HNode] = []
        var stack: [HNode] = [document]
        var visited = 0
        while let n = stack.popLast(), visited < 200_000 {
            visited += 1
            if n.nodeType == .element, let tag = n.tagName, tag == "video" || tag == "audio" { media.append(n) }
            let kids = n.flatTreeChildren
            for i in stride(from: kids.count - 1, through: 0, by: -1) { stack.append(kids[i]) }
        }
        nonisolated(unsafe) let doc = document
        nonisolated(unsafe) let list = media
        if debug { print("[HydraStreamMedia] scripts ran: \(list.count) media element(s)") }
        HostHop.toMain {
            guard !token.isRetired else { return }
            MediaElementCenter.shared.documentScriptsDidRun(root: doc, media: list)
        }
    }
}
#endif
