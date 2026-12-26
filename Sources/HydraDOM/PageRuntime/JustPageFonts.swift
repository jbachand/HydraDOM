// Connect the CSS Font Loading API to the same registrations used to measure and paint text.
import Foundation
import Just

nonisolated enum JustPageFonts {
    private typealias IndexedFace = (offset: Int, element: CSSFontFace)

    static func faces(matching descriptor: String?) -> [JustFontFaceInfo]? {
        let rules = CSSAtRuleRegistry.shared.fontFaces
        let faces = Array(rules.enumerated())
        let selected: [IndexedFace]
        if let descriptor {
            if ["caption", "icon", "menu", "message-box", "small-caption", "status-bar"]
                .contains(descriptor.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) { return [] }
            var style = ResolvedStyle()
            CSSValueParser().parseFontShorthand(descriptor, style: &style)
            guard let familyList = style.fontFamily else { return nil }
            let families = WebFontRegistry.parseFamilyList(familyList)
            guard !families.isEmpty else { return nil }
            selected = WebFontRegistry.matchingFontRules(rules, families: families, weight: style.cssFontWeight,
                                                         italic: style.fontStyle == "italic", stretch: style.cssFontStretch)
                .map { faces[$0] }
        } else { selected = faces }
        let states = WebFontRegistry.loadStates()
        var seen = Set<String>()
        return selected.compactMap { entry in
            let face = entry.element
            let id = WebFontRegistry.loadIdentity(face, at: entry.offset)
            guard seen.insert(id).inserted else { return nil }
            let weight = face.weightRange
            let label = weight.lowerBound == weight.upperBound ? String(weight.lowerBound)
                : "\(weight.lowerBound) \(weight.upperBound)"
            return JustFontFaceInfo(id: id, family: face.family, style: face.style, weight: label,
                                    display: face.display ?? "auto",
                                    status: JustFontFaceStatus(rawValue: states[id]?.rawValue ?? "unloaded") ?? .unloaded)
        }
    }

    /// `allowing`: the page's network policy (`JustPageHost.Config.effectiveNetworkPolicy`; nil = every URL).
    @MainActor static func load(_ ids: Set<String>?, pageURL: URL, baseURL: URL, abortToken: AbortToken,
                                allowing: (@Sendable (URL) -> Bool)? = nil) async -> [JustFontFaceInfo]? {
        let registry = WebFontRegistry.shared
        while !abortToken.isRetired {
            registry.load(fontFaces: CSSAtRuleRegistry.shared.fontFaces, pageURL: pageURL,
                          documentBaseURL: baseURL, matching: ids, allowing: allowing)
            let faces = faces(matching: nil) ?? []
            let relevant = ids.map { keys in faces.filter { keys.contains($0.id) } } ?? faces
            let pending = relevant.contains { $0.status == .unloaded || $0.status == .loading }
            if !pending && (ids != nil || !registry.hasPendingLoads) { return faces }
            do { try await Task.sleep(for: .milliseconds(20)) }
            catch { return nil }
        }
        return nil
    }

    // MARK: Faces made by script (the browser's 5fcd575)

    /// `HYDRADOM_JB_SCRIPT_FONTS_LEGACY=1`: no script font host (old: `new FontFace(...).load()` never settles to a face text
    /// can use). `HYDRADOM_JB_SCRIPT_FONTS_DEBUG=1` prints `[ScriptFonts]` per load / activation.
    static let scriptLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_JB_SCRIPT_FONTS_LEGACY"] == "1"
        if on { print("[ScriptFonts] script-made FontFace not wired (HYDRADOM_JB_SCRIPT_FONTS_LEGACY=1)") }
        return on
    }()
    static let scriptDebug = ProcessInfo.processInfo.environment["HYDRADOM_JB_SCRIPT_FONTS_DEBUG"] == "1"

    /// The hooks behind `new FontFace(...)` for one realm. `deliver` runs a completion on the page thread.
    /// `allowing`: the page's network policy; a face whose every source is refused fails (`load()` rejects with
    /// NetworkError) and nothing is requested.
    static func scriptHost(pageURL: URL, baseURL: @escaping () -> URL, blobURLs: JustPageBlobURLs,
                           allowing: (@Sendable (URL) -> Bool)? = nil,
                           deliver: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) -> JustScriptFontHost {
        JustScriptFontHost(load: { script, complete in
            nonisolated(unsafe) let finish = complete
            guard let (face, data) = cssFace(script, blobURLs: blobURLs) else {
                if scriptDebug { print("[ScriptFonts] \(script.family): invalid src") }
                return deliver { finish(false) }
            }
            let parsed = data.flatMap { WebFontRegistry.ParsedFont(data: $0) }
            if data != nil && parsed == nil { return deliver { finish(false) } }
            let base = baseURL(), id = script.id, family = script.family
            Task { @MainActor in
                let ok = await WebFontRegistry.shared.loadScriptFace(id: id, face: face, parsed: parsed, pageURL: pageURL, baseURL: base,
                                                                     allowing: allowing)
                if scriptDebug { print("[ScriptFonts] load \(family) (\(pageURL.host ?? "-")): \(ok ? "loaded" : "error")") }
                deliver { finish(ok) }
            }
        }, setActive: { id, active in
            if scriptDebug { print("[ScriptFonts] \(id) \(active ? "added to" : "removed from") document.fonts") }
            Task { @MainActor in WebFontRegistry.shared.setScriptFace(id, active: active) }
        }, discard: { id in
            Task { @MainActor in WebFontRegistry.shared.discardScriptFace(id) }
        })
    }

    /// The face as an `@font-face` rule, and its bytes when the script has them. nil: the `src` value is not valid.
    private static func cssFace(_ script: JustScriptFontFace, blobURLs: JustPageBlobURLs) -> (CSSFontFace, Data?)? {
        // Descriptor values cannot end the declaration they are put into.
        func value(_ text: String) -> String { text.filter { !";{}".contains($0) } }
        var source = "url(data:font/opentype,)"
        if case .css(let text) = script.source { source = text }
        let block = "font-family: x; font-weight: \(value(script.weight)); font-style: \(value(script.style)); src: \(source)"
        guard let parsed = CSSParser.parseFontFaceBlock(block) else { return nil }
        let face = CSSFontFace(family: script.family, sources: parsed.sources, localNames: parsed.localNames,
                               weightRange: parsed.weightRange, style: parsed.style)
        if case .data(let bytes) = script.source { return (face, Data(bytes)) }
        if let url = parsed.sources.first.flatMap({ URL(string: $0.url) }), url.scheme == "blob" {
            return blobURLs.resolve(url).map { (face, Data($0.bytes)) }
        }
        return (face, nil)
    }
}
