#if canImport(UIKit) && !os(watchOS)
import Foundation
import CoreGraphics
import Just
import UIKit
import QuartzCore

// MARK: - Image events and HTMLImageElement state on HydraDOM pages (2026-12-25)
//
// Port of the browser app's Just image host (`ScriptEngine`: `justImageInfo` / `imageElementIDL`, `fireImageEvent`,
// `noteImageSettled`, `loadDetachedImage` / `finishDetachedImageLoad`, `noteJustImageMutation` / `scanJustImageRoots` /
// `loadJustConnectedSource`, `loadJustDetachedSource`, `decodeJustImage`, `canDecodeImage`, the settled-image half of
// `waitForDocumentImages`). HydraDOM stream pages installed no `JustImageHost`, so on a browser app every `<img>`
// answered `naturalWidth` 0 and `complete` false, no `load` / `error` ever fired, and `new Image()` / `img.decode()`
// never settled: lazy-load libraries that reveal an image on its `load` (a class swap from an opacity-0 / grey
// placeholder, `lazysizes`' `lazyloaded`, React image components) left it hidden, and script image probes waited
// forever. Page thread only (the callbacks Just makes and `HydraScriptCore.onPage`). `HYDRADOM_IMAGE_EVENTS_LEGACY=1` =
// none of it (old); `HYDRADOM_IMAGE_EVENTS_DEBUG=1` (or `HYDRADOM_DEBUG=1`) prints `[HydraImg] event …` lines.
nonisolated final class HydraPageImages: @unchecked Sendable {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_EVENTS_LEGACY"] == "1"
        if on { print("[HydraImg] page image events off: no load / error, naturalWidth 0 (HYDRADOM_IMAGE_EVENTS_LEGACY=1)") }
        return on
    }()
    static let debug: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["HYDRADOM_IMAGE_EVENTS_DEBUG"] == "1" || env["HYDRADOM_DEBUG"] == "1"
    }()
    /// `HYDRADOM_IMAGE_EARLY_FETCH=0`: script-set connected images are left to the renderer (as the browser app's switch).
    static let connectedFetchEnabled = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_EARLY_FETCH"] != "0"

    private let core: HydraScriptCore
    private let baseURL: URL
    /// A natural-size stamp this class wrote changed layout inputs: the page's mutation notice (relayout).
    private let changed: (HNode) -> Void

    /// The source key an image's `load` / `error` was fired for (HTML: one event per "update the image data").
    private var eventKeys: [UUID: String] = [:]
    /// Images fetched here (detached, script-set connected, `decode()`).
    private var inFlight: [UUID: Request] = [:]
    /// Images whose own load failed (`complete` is true for a broken image).
    private var broken: Set<UUID> = []
    private let requests = ImageEarlyFetch.Requests()
    private var pendingRoots: [UUID: HNode] = [:]

    nonisolated final class Request: @unchecked Sendable {
        let source: String
        let url: URL?
        let density: Double
        let requiresDecode: Bool
        var retainedImage: HNode?
        var completions: [(Bool) -> Void] = []
        init(source: String, url: URL?, density: Double, requiresDecode: Bool) {
            self.source = source; self.url = url; self.density = density; self.requiresDecode = requiresDecode
        }
        func finish(decoded: Bool) {
            retainedImage = nil
            let callbacks = completions
            completions.removeAll()
            for callback in callbacks { callback(decoded) }
        }
    }

    init(core: HydraScriptCore, baseURL: URL, changed: @escaping (HNode) -> Void) {
        self.core = core
        self.baseURL = baseURL
        self.changed = changed
    }

    private func log(_ s: @autoclosure () -> String) { if Self.debug { print("[HydraImg] event " + s()) } }

    // MARK: Install (page thread, before scripts run)

    /// The mutation hook half (set on `hooks` before `JustPageHost` is made).
    func noteMutationHook() -> (JustDOMMutation) -> Void {
        { [weak self] m in self?.noteMutation(m) }
    }

    func attach(to page: JustPageHost) {
        guard let ctx = page.context else { return }
        ctx.imageHost = JustImageHost(info: { [weak self] target in
            guard let self, let image = hnode(host: target) else {
                return JustImageInfo(currentSrc: "", naturalWidth: 0, naturalHeight: 0, complete: false)
            }
            return self.info(image)
        }, decode: { [weak self, weak page] target, complete in
            let finish: (Bool) -> Void = { decoded in
                complete(decoded)
                page?.wakeSoon()   // the decode callback posts a DOM task after the image event's checkpoint
            }
            guard let self, let image = hnode(host: target), !self.core.abort.isRetired else { finish(false); return }
            self.decode(image, finish)
        }, updateDetachedSource: { [weak self, weak page] target in
            guard let self, let page, page.isOpen, !self.core.abort.isRetired,
                  let image = hnode(host: target) else { return }
            self.loadDetachedSource(image)
        })
        log("installed on \(baseURL.host ?? baseURL.absoluteString)")
    }

    // MARK: HTMLImageElement members (`imageElementIDL`)

    private func absolute(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("data:") { return s }
        return URL(string: s, relativeTo: baseURL)?.absoluteString ?? s
    }

    func info(_ node: HNode) -> JustImageInfo {
        let src = node.attributeValue("src") ?? ""
        let srcset = node.attributeValue("srcset") ?? ""
        let inPicture = node.parent?.tagName?.lowercased() == "picture"
        var current = ""
        if let v = node.attributeValue("__currentsrc") ?? node.attributeValue("data-rn-current-src"), !v.isEmpty {
            current = absolute(v)
        } else if srcset.isEmpty, !inPicture, !src.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            current = absolute(src)   // without srcset / <picture> the only candidate is `src`
        }
        func natural(_ keys: [String]) -> UInt32 {
            for key in keys {
                if let v = node.attributeValue(key).flatMap(Double.init), v.isFinite, v > 0 {
                    return UInt32(min(floor(v + 1e-6), Double(UInt32.max)))
                }
            }
            return 0
        }
        var complete = false
        if inFlight[node.id] == nil {
            if src.isEmpty, srcset.isEmpty, !inPicture { complete = true }
            else if node.attributeValue("__intrinsicwidth") != nil || node.attributeValue("__imageerror") != nil
                        || broken.contains(node.id) { complete = true }
        }
        return JustImageInfo(currentSrc: current,
                             naturalWidth: natural(["__intrinsicwidth", "data-rn-natural-width"]),
                             naturalHeight: natural(["__intrinsicheight", "data-rn-natural-height"]),
                             complete: complete)
    }

    // MARK: load / error (`fireImageEvent`, `noteImageSettled`)

    private func fire(_ type: String, at node: HNode) {
        let key = PageRules.imageEventKey(node)
        guard eventKeys[node.id] != key else { return }
        guard let page = core.page, page.isOpen, !core.abort.isRetired else { return }
        eventKeys[node.id] = key
        log("\(type) <\(node.tagName ?? "?")> class=\((node.attributeValue("class") ?? "").prefix(40)) src=…\((node.attributeValue("src") ?? "").suffix(50))")
        page.fire(type, at: node)
    }

    /// The renderer decoded (or failed) an in-document image (`HydraPageHost.handleImageDidDecode`): its event.
    func noteSettled(_ node: HNode, eventKey: String) {
        guard node.tagName == "img", PageRules.imageEventKey(node) == eventKey else { return }
        if node.attributeValue("__imageerror") != nil {
            fire("error", at: node)
            // The box now paints the broken-image picture (HydraBrokenImage.swift): walk it again.
            if !HydraBrokenImage.legacy { changed(node) }
        } else if node.attributeValue("__intrinsicwidth") != nil || node.attributeValue("__intrinsicratio") != nil {
            fire("load", at: node)
        }
    }

    // MARK: Fetches made here (`loadDetachedImage` / `finishDetachedImageLoad`)

    private func loadDetached(_ node: HNode, selectedURL: URL?, density: Double,
                              decoded: ((Bool) -> Void)? = nil, automatic: Bool = false) {
        let raw = (node.attributeValue("src") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceKey = PageRules.imageSourceKey(node)
        // Automatic loads use the source picker and policy check; never the raw src after they rejected it.
        let url: URL? = automatic ? selectedURL : (selectedURL ?? (raw.isEmpty ? nil
            : (raw.lowercased().hasPrefix("data:") ? URL(string: raw) : URL(string: raw, relativeTo: baseURL)?.absoluteURL)))
        let requiresDecode = decoded != nil || automatic
        if let url, refusedByPolicy(url) {
            if Self.policyDebug { print("[HydraPageImages] network policy refused detached image \(url.host ?? "?")") }
            if let decoded { decoded(false); return }
            broken.insert(node.id)
            core.onPage { [weak self] _ in self?.fire("error", at: node) }
            return
        }
        if url == nil, !automatic {
            if let decoded { decoded(false); return }
            broken.insert(node.id)
            core.onPage { [weak self] _ in self?.fire("error", at: node) }
            return
        }
        if let request = inFlight[node.id], request.source == sourceKey, request.url == url,
           request.density == density, !requiresDecode || request.requiresDecode {
            if let decoded { request.completions.append(decoded) }
            if automatic { request.retainedImage = node }
            return
        }
        broken.remove(node.id)
        if automatic { eventKeys[node.id] = nil }
        let request = Request(source: sourceKey, url: url, density: density, requiresDecode: requiresDecode)
        if let decoded { request.completions.append(decoded) }
        if automatic { request.retainedImage = node }
        inFlight.updateValue(request, forKey: node.id)?.finish(decoded: false)
        nonisolated(unsafe) let n = node
        guard let url else {
            core.onPage { [weak self] _ in self?.finishDetached(request, node: n, size: nil) }
            return
        }
        log("fetch \(automatic ? "detached" : decoded != nil ? "decode" : "image") \(url.absoluteString.suffix(70))")
        let weakNode = HWeakRef(wrappedValue: node)
        let core = self.core
        HostHop.toMain { [weak self] in
            // The renderer's decoded-image cache (`drawImage` finds it), as the browser app's
            // `CanvasBitmapStore.loadImage`.
            CanvasBitmapStore.shared.loadImage(url: url, for: weakNode.wrappedValue, decode: request.requiresDecode) { size in
                core.onPage { _ in
                    guard let self, let node = weakNode.wrappedValue else { return }
                    self.finishDetached(request, node: node, size: size)
                }
            }
        }
    }

    private func finishDetached(_ request: Request, node: HNode, size: CGSize?, stampFailure: Bool = false) {
        guard !core.abort.isRetired, inFlight[node.id] === request else { return }
        inFlight.removeValue(forKey: node.id)
        if request.requiresDecode, (node.justOwnerDocument as? HNode) != core.page?.config.document {
            request.finish(decoded: false)
            return
        }
        guard PageRules.imageSourceKey(node) == request.source else { request.finish(decoded: false); return }
        if let url = request.url, let size, size.width > 0, size.height > 0 {
            broken.remove(node.id)
            node.setAttribute(name: "__currentsrc", value: url.absoluteString)
            if node.attributeValue("__imageerror") != nil { node.removeAttribute(name: "__imageerror") }
            node.setAttribute(name: "__intrinsicwidth", value: String(format: "%.2f", size.width / request.density))
            node.setAttribute(name: "__intrinsicheight", value: String(format: "%.2f", size.height / request.density))
            fire("load", at: node)
            request.finish(decoded: true)
        } else {
            if request.requiresDecode || stampFailure {
                if let url = request.url { node.setAttribute(name: "__currentsrc", value: url.absoluteString) }
                else if node.attributeValue("__currentsrc") != nil { node.removeAttribute(name: "__currentsrc") }
                node.setAttribute(name: "__imageerror", value: "1")
                for name in ["__intrinsicwidth", "__intrinsicheight", "__intrinsicratio"] where node.attributeValue(name) != nil {
                    node.removeAttribute(name: name)
                }
            }
            broken.insert(node.id)
            fire("error", at: node)
            request.finish(decoded: false)
        }
    }

    /// HTTP images use their document's request policy; local files stay inside the page directory.
    /// The page's network policy (`HydraNetworkPolicy`, via `JustPageHost.Config.effectiveNetworkPolicy`) covers the
    /// images fetched here too: with `.none`, `<img src>` / `new Image().src` reach no server (an answer page cannot
    /// send data out through an image URL). `HYDRADOM_IMAGE_POLICY_LEGACY=1` = images ignore the policy.
    static let policyLegacy = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_POLICY_LEGACY"] == "1"
    static let policyDebug = ProcessInfo.processInfo.environment["HYDRADOM_IMAGE_POLICY_DEBUG"] == "1"
    private func refusedByPolicy(_ url: URL) -> Bool {
        guard !Self.policyLegacy, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let allows = core.page?.config.effectiveNetworkPolicy else { return false }
        return !allows(url)
    }

    private static func canDecode(_ url: URL, node: HNode, documentURL: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "data": return true
        case "blob": return !RenderImagePipeline.blobImagesLegacy   // the blob URL store (RenderImagePipeline.loadData)
        case "http", "https":
            if node.attributeValue("crossorigin") == nil { return true }
            return RenderImagePipeline.Source(url, node: node).cors != nil
        case "file":
            guard documentURL.isFileURL else { return false }
            let directory = documentURL.deletingLastPathComponent().resolvingSymlinksInPath().path
            return url.resolvingSymlinksInPath().path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
        default: return false
        }
    }

    private func selection(_ node: HNode) -> ImageSourceResolver.Selection? {
        guard let s = ImageEarlyFetch.selection(for: node, baseURL: baseURL),
              Self.canDecode(s.url, node: node, documentURL: baseURL) else { return nil }
        return s
    }

    /// `img.decode()` (`decodeJustImage`).
    private func decode(_ node: HNode, _ completion: @escaping (Bool) -> Void) {
        guard let s = selection(node) else { completion(false); return }
        loadDetached(node, selectedURL: s.url, density: max(s.density, 0.0001), decoded: completion)
    }

    /// A source change on an image outside the document (`new Image().src = …`; `loadJustDetachedSource`).
    private func loadDetachedSource(_ node: HNode) {
        if node.attributeValue("src") == nil, node.attributeValue("srcset") == nil {
            inFlight.removeValue(forKey: node.id)?.finish(decoded: false)
            eventKeys.removeValue(forKey: node.id)
            broken.remove(node.id)
            for name in ["__currentsrc", "__imageerror", "__intrinsicwidth", "__intrinsicheight", "__intrinsicratio"]
                where node.attributeValue(name) != nil { node.removeAttribute(name: name) }
            return
        }
        let s = selection(node)
        loadDetached(node, selectedURL: s?.url, density: max(s?.density ?? 1, 0.0001), automatic: true)
    }

    // MARK: Script-set connected images (`noteJustImageMutation` / `scanJustImageRoots` / `loadJustConnectedSource`)
    //
    // The renderer only loads what it paints: an image a script gives a source while it is hidden (an opacity-0
    // placeholder waiting for its `load`, `display: none` until loaded) would never load. WebKit fetches every
    // connected `<img>` with a source, painted or not.

    private func noteMutation(_ mutation: JustDOMMutation) {
        guard Self.connectedFetchEnabled, let node = hnode(host: mutation.target) else { return }
        let roots: [HNode]
        switch mutation.kind {
        case .attributes:
            guard let name = mutation.attributeName else { return }
            if node.tagName == "img", ["src", "srcset", "sizes", "loading", "crossorigin", "referrerpolicy"].contains(name) {
                roots = [node]
            } else if node.tagName == "source", let picture = node.parent, picture.tagName == "picture",
                      ["srcset", "sizes", "media", "type"].contains(name) {
                roots = picture.childElements.filter { $0.tagName == "img" }
            } else { return }
        case .childList:
            if node.tagName == "picture" {
                roots = node.childElements.filter { $0.tagName == "img" }
            } else {
                roots = mutation.addedNodes.compactMap { hnode(host: $0) }.filter { $0.nodeType == .element }
            }
        default: return
        }
        guard !roots.isEmpty else { return }
        let schedule = pendingRoots.isEmpty
        for root in roots { pendingRoots[root.id] = root }
        if schedule { core.onPage { [weak self] _ in self?.scanRoots() } }
    }

    private func scanRoots() {
        let roots = Array(pendingRoots.values)
        pendingRoots.removeAll(keepingCapacity: true)
        guard let document = core.page?.config.document, !core.abort.isRetired else { return }
        var seen = Set<UUID>()
        for root in roots {
            var top = root
            while let parent = top.parent { top = parent }
            guard top == document else { continue }
            scan(root, seen: &seen)
        }
    }

    private func scan(_ root: HNode, seen: inout Set<UUID>) {
        var stack = [root]
        while let node = stack.popLast() {
            guard seen.insert(node.id).inserted else { continue }
            if node.tagName == "img" {
                if node.attributeValue("loading")?.lowercased() != "lazy" { loadConnected(node) }
            } else if node.tagName != "template" && node.tagName != "script" && node.tagName != "style" {
                stack.append(contentsOf: node.childElements.reversed())
            }
        }
    }

    /// Parser-inserted images get no mutation: the settled half of the browser app's `waitForDocumentImages` plus the
    /// fetch of every non-lazy image the renderer has not settled (it paints only what is visible / not culled). Called
    /// once the document is parsed (before `DOMContentLoaded`).
    func scanDocument(_ document: HNode) {
        guard Self.connectedFetchEnabled, !core.abort.isRetired else { return }
        var seen = Set<UUID>()
        var count = 0
        var stack = [document]
        while let node = stack.popLast() {
            if node.tagName == "img" {
                let src = (node.attributeValue("src") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let srcset = (node.attributeValue("srcset") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !(src.isEmpty && srcset.isEmpty) else { continue }
                if eventKeys[node.id] == PageRules.imageEventKey(node) { continue }
                if node.attributeValue("__imageerror") != nil { fire("error", at: node); continue }
                if node.attributeValue("__intrinsicwidth") != nil || node.attributeValue("__intrinsicratio") != nil {
                    fire("load", at: node); continue
                }
                if node.attributeValue("loading")?.lowercased() == "lazy" { continue }
                count += 1
                scan(node, seen: &seen)
            } else if node.tagName != "template" && node.tagName != "script" && node.tagName != "style" {
                stack.append(contentsOf: node.childElements.reversed())
            }
        }
        log("document scan: \(count) image(s) fetched for load events")
    }

    // MARK: The window `load` waits for images (the browser app `waitForDocumentImages`)

    /// `HYDRADOM_LOAD_WAITS_FOR_IMAGES_LEGACY=1`: the window `load` fires right after `DOMContentLoaded` (old).
    static let loadWaitLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_LOAD_WAITS_FOR_IMAGES_LEGACY"] == "1"
        if on { print("[HydraImg] window load does not wait for images (HYDRADOM_LOAD_WAITS_FOR_IMAGES_LEGACY=1)") }
        return on
    }()

    /// HTML "the end" step 7: `done` runs once every non-lazy document image with a source has loaded or failed
    /// (its fetch here, started by `scanDocument`, or the renderer's decode), or after `timeout` seconds. Page thread.
    func waitForDocumentImages(_ document: HNode, timeout: Double = 3, _ done: @escaping () -> Void) {
        let deadline = CACurrentMediaTime() + timeout
        let start = CACurrentMediaTime()
        let schedule = HydraScriptCore.schedule(core.abort)
        nonisolated(unsafe) let doc = document
        nonisolated(unsafe) let finish = done
        func check() {
            guard !core.abort.isRetired else { return }
            let pending = pendingDocumentImages(doc)
            if pending == 0 || CACurrentMediaTime() >= deadline {
                log(String(format: "window load after %.0f ms (%d image(s) still pending)", (CACurrentMediaTime() - start) * 1000, pending))
                finish()
                return
            }
            schedule(40) { check() }
        }
        check()
    }

    private func pendingDocumentImages(_ document: HNode) -> Int {
        var pending = 0
        var stack = [document]
        var visited = 0
        while let node = stack.popLast(), visited < 100_000 {
            visited += 1
            if node.tagName == "img" {
                if inFlight[node.id] != nil, node.attributeValue("loading")?.lowercased() != "lazy" { pending += 1 }
            } else if node.tagName != "template" && node.tagName != "script" && node.tagName != "style" {
                stack.append(contentsOf: node.childElements.reversed())
            }
        }
        return pending
    }

    private func loadConnected(_ node: HNode) {
        guard let s = ImageEarlyFetch.selection(for: node, baseURL: baseURL) else {
            if node.attributeValue("src") == nil && node.attributeValue("srcset") == nil { loadDetachedSource(node) }
            return
        }
        guard Self.canDecode(s.url, node: node, documentURL: baseURL) else { return }
        guard !refusedByPolicy(s.url) else {
            if Self.policyDebug { print("[HydraPageImages] network policy refused image \(s.url.host ?? "?")") }
            return
        }
        let source = PageRules.imageSourceKey(node)
        let density = max(s.density, 0.0001)
        let url = s.url
        let key = PageRules.imageEventKey(node, sourceKey: source, selectedURL: url)
        if eventKeys[node.id] == key { return }
        if let existing = inFlight[node.id], existing.source == source, existing.url == url, existing.density == density { return }
        let request = Request(source: source, url: url, density: density, requiresDecode: false)
        inFlight.updateValue(request, forKey: node.id)?.finish(decoded: false)
        let weakNode = HWeakRef(wrappedValue: node)
        let baseURL = self.baseURL
        requests.fetch(RenderImagePipeline.Source(url, node: node)) { [weak self, core] pixels in
            core.onPage { _ in
                guard let self, let node = weakNode.wrappedValue, !core.abort.isRetired,
                      self.inFlight[node.id] === request else { return }
                guard (node.justOwnerDocument as? HNode) == core.page?.config.document,
                      PageRules.imageSourceKey(node) == source,
                      let selected = ImageEarlyFetch.selection(for: node, baseURL: baseURL),
                      selected.url == url, selected.density == s.density else {
                    self.inFlight.removeValue(forKey: node.id)
                    return
                }
                let keys = ["__intrinsicwidth", "__intrinsicheight", "__intrinsicratio", "__imageerror"]
                let prior = keys.map { node.attributeValue($0) }
                self.finishDetached(request, node: node, size: pixels, stampFailure: true)
                if keys.map({ node.attributeValue($0) }) != prior { self.changed(node) }
            }
        }
    }
}
#endif
