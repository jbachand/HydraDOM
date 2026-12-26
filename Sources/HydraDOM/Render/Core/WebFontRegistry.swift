#if canImport(UIKit)
import UIKit
import SwiftUI
import CoreText
import CryptoKit
import os
import os.log

nonisolated enum CSSFontLoadState: String, Sendable {
    case unloaded, loading, loaded, error
}

nonisolated private let cssFontLoadStates = OSAllocatedUnfairLock(initialState: [String: CSSFontLoadState]())

/// Downloads `@font-face` web fonts, and maps a CSS `font-family` list + weight
/// + style + stretch onto a concrete `UIFont` the way WebKit iOS does.
///
/// Flow:
///   1. `load(fontFaces:pageURL:)` is called once per render with the at-rules
///      collected by `CSSAtRuleRegistry`. Each rule is its own face (Fonts 4
///      §4.1): it fetches the rule's first usable `src` in order (a failed
///      source falls through to the next, an unsupported `format()` is
///      skipped — §4.3), sending `Referer` (a product site's `/wss/fonts` CDN wants
///      it), caches the file under `Caches/WebFonts`, and keeps the file's
///      **font descriptors** — the font is *not* registered process-wide, so two
///      files with the same PostScript name (a WOFF and a TTF of one face, the
///      unicode-range subsets of a hosted web font) stay distinct. Several
///      rules sharing one file each get their own face (11-11).
///   2. Text keeps painting in the fallback face meanwhile (`font-display: swap`
///      behaviour for every value).
///   3. When a face arrives, `fontDidLoad` fires so the app can re-run layout +
///      paint with the real metrics.
///
/// Resolution (`resolveFace`, Fonts 4 §5): the family list is parsed per §2.1 (quoted names are names, unquoted
/// identifier sequences collapse their white space, generic keywords only unquoted); for each family the faces are
/// matched per §5.2 (stretch, then style, then weight) — web faces first (an `@font-face` family shadows an installed
/// one), then installed families, generics (WebKit iOS: serif = Times, sans-serif = Helvetica, monospace = Courier,
/// math = STIX Two Math, ui-monospace = SF Mono), system aliases. The first family that resolves is the primary font;
/// every later one that resolves goes on the primary's CoreText **cascade list**, ahead of the system fallback, so a
/// glyph missing from the first family comes from the next listed one (§5, per-character matching). Nothing matching ⇒
/// the UA default (Times). Synthetic bold/oblique per §7.1.
@MainActor
public final class WebFontRegistry {
    public static let shared = WebFontRegistry()

    private static let log = Logger(subsystem: "HydraDOM", category: "WebFont")

    /// Hook the app must set once (see `renderengine.swift`): triggers a relayout
    /// when a web font finishes downloading. Called on the main actor, coalesced
    /// so a burst of font arrivals produces one relayout.
    public var fontDidLoad: (() -> Void)?

    /// Bumped every time a new face registers. Useful as a render-token input.
    public private(set) var generation: Int = 0

    /// perf fix (incremental layout fallbacks): bumped only when a face that registered changes what some family list
    /// *already resolved* picks — the web face chosen for one of its families (Fonts 4 §5.2) — i.e. when text laid out
    /// so far can have new metrics. a product site declares 36 SF faces and uses a handful; every other arrival changes
    /// no laid-out box, so a forced layout flush keeps its incremental base across it.
    public nonisolated var layoutGeneration: Int { webFontFaceBox.currentLayoutEpoch() }
    /// `layoutGeneration` without the main-actor `shared` (a layout pass off main: HydraDOM's page-thread render).
    public nonisolated static var layoutGenerationNow: Int { webFontFaceBox.currentLayoutEpoch() }

    // MARK: - Registered faces

    /// Absolute URL → the file's descriptors once loaded (11-11: later rules
    /// that name an already-loaded file register from here).
    private var loadedSources: [String: [CTFontDescriptor]] = [:]
    /// Absolute URL → faces waiting for an in-flight fetch of that file.
    private var waitingFaces: [String: [(face: CSSFontFace, order: Int, rest: [URL])]] = [:]
    private var failedSources: Set<String> = []
    /// Faces already started, keyed by rule identity (the registry hands us the
    /// whole list on every render).
    private var startedFaces: Set<String> = []
    private var knownFamilies: Set<String> = []     // normalised families with a face in flight or registered
    private var relayoutScheduled = false
    private var loadEpoch = 0
    /// perf sweep (PerfTrace summary).
    var perfCount: String { "loadedSources=\(loadedSources.count) waiting=\(waitingFaces.count) started=\(startedFaces.count)" }

    private init() {}

    // MARK: - Public API

    /// Keywords that resolve to the San Francisco system face. (`BlinkMacSystemFont` is *not* one in WebKit — it is an
    /// unknown family there)
    nonisolated static let systemAliases: Set<String> = [
        "-apple-system", "-apple-system-body", "system-ui", "ui-sans-serif", "-apple-system-font",
    ]

    /// SF family *names*. iOS has no installed family by these names, so in WebKit `'SF Pro Text', 'Helvetica Neue'` is
    /// Helvetica Neue unless the page serves an `@font-face` for it (a product site does). We stand in the system face
    /// — the same design — whenever no web face answers: a known deviation for pages that name SF without serving it
    /// (probe q11: 173.3 vs Helvetica Neue's 172.4), kept because restricting it to declared families put a product
    /// site's footer (`.ac-gf-sosumi`, whose SF face is not in place when the reference is taken) a line short.
    nonisolated static let sfFamilyNames: Set<String> = [
        "sf pro", "sf pro text", "sf pro display", "sf pro icons",
        "sfprotext", "sfprodisplay", "sfproicons",
        "sf ui text", "sf ui display",
        ".sfnstext", ".sfnsdisplay", ".sf ns text", ".sf ns display", ".sfns",
    ]

    /// Kicks off loads for every face not already started. `documentBaseURL` (HTML §2.4.1, `<base href>`): a face from
    /// an embedded `<style>` (no `sheetURL`) resolves its relative `src` against the document's base URL, like every
    /// other URL in that sheet (HTML §4.2.6: the `<style>` sheet's base URL is its node document's base URL; CSS Values
    /// 4 §4.5). `pageURL` stays the document URL (the Referer). (20 px tall against WebKit's 21.)
    /// `HYDRADOM_FONT_BASE_LEGACY=1`: resolve against the page URL as before (A/B).
    nonisolated static let fontBaseLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FONT_BASE_LEGACY"] == "1"
    /// `allowing`: a host's network policy (`HydraRenderView.allowsNetworkURL`); a refused http(s) source is
    /// skipped as if absent (the face falls back). nil = every source.
    public func load(fontFaces: [CSSFontFace], pageURL: URL?, documentBaseURL: URL? = nil,
                     matching only: Set<String>? = nil, allowing: ((URL) -> Bool)? = nil) {
        guard !fontFaces.isEmpty else { return }
        for (order, face) in fontFaces.enumerated() {
            let identity = Self.loadIdentity(face, at: order)
            if let only, !only.contains(identity) { continue }
            guard startedFaces.insert(identity).inserted else { continue }
            cssFontLoadStates.withLock { $0[identity] = .loading }
            knownFamilies.insert(Self.normalizedFamily(face.family))
            webFontFaceBox.declare(Self.normalizedFamily(face.family))

            // `local(...)` — free, no network.
            if let localName = face.localNames.first(where: { UIFont(name: $0, size: 12) != nil }) {
                addEntry(face: face, order: order,
                         descriptor: CTFontDescriptorCreateWithNameAndSize(localName as CFString, 0))
                continue
            }

            let base = face.sheetURL ?? (Self.fontBaseLegacy ? nil : documentBaseURL) ?? pageURL
            var urls = Self.usableSources(for: face).compactMap {
                URL(string: $0.url, relativeTo: base)?.absoluteURL
            }
            if let allowing {
                urls.removeAll { u in ["http", "https"].contains(u.scheme?.lowercased() ?? "") && !allowing(u) }
            }
            startNextSource(face: face, order: order, urls: urls, referer: pageURL)
        }
    }

    /// a font file is still in flight or its relayout has not been issued yet — our side of `document.fonts.ready`,
    /// which `VisualComparisonEngine` waits on (bounded) before capturing. Read-only; nothing here changes font
    /// loading.
    public var hasPendingLoads: Bool { !waitingFaces.isEmpty || relayoutScheduled }

    nonisolated static func loadIdentity(_ face: CSSFontFace, at order: Int) -> String {
        "\(order)|\(face.family)|\(face.weightRange)|\(face.style)|\(face.sheetURL?.absoluteString ?? "")|"
            + face.sources.map(\.url).joined(separator: ",") + "|" + face.localNames.joined(separator: ",")
    }

    nonisolated static func loadStates() -> [String: CSSFontLoadState] {
        cssFontLoadStates.withLock { $0 }
    }

    nonisolated static func matchingFontRules(_ rules: [CSSFontFace], families: [FamilyName],
                                                weight: Int, italic: Bool, stretch: CGFloat) -> [Int] {
        families.flatMap { family -> [Int] in
            if family.unquoted && (genericFamily(family.key) != nil || systemAliases.contains(family.key)) { return [] }
            let indices = rules.indices.filter { normalizedFamily(rules[$0].family) == family.key }
            let keys = indices.map { i in
                FaceKey(weightLo: CGFloat(rules[i].weightRange.lowerBound), weightHi: CGFloat(rules[i].weightRange.upperBound),
                        stretchLo: 100, stretchHi: 100, italic: rules[i].style != "normal")
            }
            return matchFaces(keys, weight: CGFloat(weight), italic: italic, stretch: stretch).map { indices[$0] }
        }
    }

    /// Whether any `@font-face` declared this family (registered or still loading).
    public func declaresFamily(_ family: String) -> Bool {
        knownFamilies.contains(Self.normalizedFamily(family))
    }

    /// The renderer's single entry point: CSS family list → `UIFont`.
    public func font(familyList: String?, weight: Int, italic: Bool, size: CGFloat) -> UIFont {
        Self.resolveFont(familyList: familyList, weight: weight, italic: italic, size: size)
    }

    /// The same resolution as `font(familyList:weight:italic:size:)`, callable
    /// from any thread.
    ///
    /// Text *measurement* (`CoreTextMeasurer`) runs on the layout thread, off the
    /// main actor, and must pick exactly the face paint will use. The registered
    /// faces therefore live in a lock-protected box (`webFontFaceBox`).
    public nonisolated static func resolveFont(familyList: String?, weight: Int, italic: Bool,
                                               size: CGFloat, stretch: CGFloat = 100,
                                               synthesis: UInt8 = 7) -> UIFont {
        resolveFace(familyList: familyList, weight: weight, italic: italic, size: size,
                    stretch: stretch, synthesis: synthesis).font
    }

    /// A resolved face and whether WebKit would embolden it (Fonts 4 §7.1).
    public struct ResolvedFace {
        public let font: UIFont
        /// WebKit's synthetic-bold advance: every glyph is `size / 36` wider
        /// (measured on iOS WKWebView: LBox 16 px +0.444/glyph, Chalkduster 14 px
        /// +0.389, LBox 30 px +0.833). 0 when the face is used as is.
        public let syntheticBoldOffset: CGFloat
    }

    /// `resolveFont` plus the synthesis the chosen face needs. Cached per
    /// (list, weight, style, stretch, synthesis, size) and web-font generation.
    public nonisolated static func resolveFace(familyList: String?, weight: Int, italic: Bool,
                                               size: CGFloat, stretch: CGFloat = 100,
                                               synthesis: UInt8 = 7) -> ResolvedFace {
        let key = FaceCacheKey(list: familyList ?? "", weight: weight, italic: italic,
                               size: size, stretch: stretch, synthesis: synthesis)
        if let hit = webFontFaceBox.cachedFace(key) { return hit }
        let epoch = webFontFaceBox.currentAddEpoch()
        let face = computeFace(familyList: familyList, weight: weight, italic: italic, size: size,
                               stretch: stretch, synthesis: synthesis)
        webFontFaceBox.storeFace(face, for: key)
        webFontFaceBox.noteUsed(key, addEpochAtResolve: epoch)
        return face
    }

    /// Clears registrations (page teardown).
    public func reset() {
        loadEpoch += 1
        webFontFaceBox.removeAll()
        cssFontLoadStates.withLock { $0.removeAll() }
        knownFamilies.removeAll()
        loadedSources.removeAll()
        waitingFaces.removeAll()
        failedSources.removeAll()
        startedFaces.removeAll()
        scriptFaces.removeAll()
        CanvasFont.fontsChanged()
    }

    // MARK: - Faces made by script (`new FontFace(...)`; the browser's 5fcd575, a browser app: JustPageHost.installScriptFonts)

    /// A parsed font file on its way between threads.
    nonisolated struct ParsedFont: @unchecked Sendable {
        let descriptors: [CTFontDescriptor]
        init?(data: Data) {
            guard let found = WebFontRegistry.fontDescriptors(data: data, fileURL: URL(fileURLWithPath: "/")), !found.isEmpty else { return nil }
            descriptors = found
        }
        init(descriptors: [CTFontDescriptor]) { self.descriptors = descriptors }
    }
    private var scriptFaces: [String: (face: CSSFontFace, font: ParsedFont, order: Int)] = [:]
    private var nextScriptOrder = 1 << 24   // after every CSS rule

    /// Stores a face whose data the script gave (`parsed`), or loads its `src`. It is not used until `setScriptFace`.
    /// `HYDRADOM_NONBROWSING_FEATURES_DEBUG=1`: an `[EveryPage]` line per source the page's policy refused.
    nonisolated static let policyDebug = ProcessInfo.processInfo.environment["HYDRADOM_NONBROWSING_FEATURES_DEBUG"] == "1"
    /// `allowing`: the page's network policy (HydraStreamPage); a refused http(s) source is skipped (no request), so
    /// with every source refused the face fails and `load()` rejects with NetworkError, as Safari for a blocked load.
    func loadScriptFace(id: String, face: CSSFontFace, parsed: ParsedFont?, pageURL: URL, baseURL: URL,
                        allowing: ((URL) -> Bool)? = nil) async -> Bool {
        let epoch = loadEpoch
        var font = parsed
        if font == nil, let name = face.localNames.first(where: { UIFont(name: $0, size: 12) != nil }) {
            font = ParsedFont(descriptors: [CTFontDescriptorCreateWithNameAndSize(name as CFString, 0)])
        }
        for source in font == nil ? Self.usableSources(for: face) : [] {
            guard let url = URL(string: source.url, relativeTo: baseURL)?.absoluteURL else { continue }
            if let allowing, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !allowing(url) {
                if Self.policyDebug { print("[EveryPage] script FontFace: network policy refused \(url.host ?? "?")") }
                continue
            }
            guard let data = try? await HTMLFetcher().fetchData(url: url, referer: pageURL,
                                                                acceptHeader: "font/woff2,font/woff,font/ttf,*/*;q=0.8"),
                  let loaded = ParsedFont(data: data) else { continue }
            font = loaded
            break
        }
        guard epoch == loadEpoch, let font else { return false }
        nextScriptOrder += 1
        scriptFaces[id] = (face, font, nextScriptOrder)
        return true
    }

    /// The face entered or left `document.fonts`.
    func setScriptFace(_ id: String, active: Bool) {
        guard let entry = scriptFaces[id] else { return }
        let family = Self.normalizedFamily(entry.face.family)
        let before = layoutGeneration
        if active {
            knownFamilies.insert(family)
            for descriptor in entry.font.descriptors { addEntry(face: entry.face, order: entry.order, descriptor: descriptor) }
        } else {
            webFontFaceBox.remove(order: entry.order)
            generation += 1
            webFontFaceBox.recheckUsed(family: family)
        }
        CanvasFont.fontsChanged()
        if layoutGeneration != before { scheduleRelayout() }
    }

    func discardScriptFace(_ id: String) {
        guard scriptFaces[id] != nil else { return }
        setScriptFace(id, active: false)
        scriptFaces[id] = nil
    }

    // MARK: - Weight mapping

    /// `Font.Weight` → numeric CSS weight.
    public nonisolated static func cssWeight(from weight: Font.Weight?) -> Int {
        guard let weight else { return 400 }
        switch weight {
        case .ultraLight: return 200
        case .thin: return 100
        case .light: return 300
        case .regular: return 400
        case .medium: return 500
        case .semibold: return 600
        case .bold: return 700
        case .heavy: return 800
        case .black: return 900
        default: return 400
        }
    }

    /// Numeric CSS weight 100...900 → the nearest `UIFont.Weight`.
    public nonisolated static func uiWeight(fromCSS weight: Int) -> UIFont.Weight {
        switch weight {
        case ..<150: return .ultraLight
        case ..<250: return .thin
        case ..<350: return .light
        case ..<450: return .regular
        case ..<550: return .medium
        case ..<650: return .semibold
        case ..<750: return .bold
        case ..<850: return .heavy
        default: return .black
        }
    }

    // MARK: - Fonts 4 §2.1 family lists

    /// One entry of a `font-family` list.
    struct FamilyName: Hashable, Sendable {
        /// Quoted: the string. Unquoted: the identifiers joined by one space.
        let name: String
        /// Unquoted (only then can it be a generic keyword).
        let unquoted: Bool
        var key: String { name.lowercased() }
    }

    /// Fonts 4 §2.1: a comma-separated list of `<family-name>` (a string, or a
    /// sequence of identifiers whose white space collapses to one space —
    /// `Helvetica   Neue` is `Helvetica Neue`, 11-3) and unquoted generic
    /// keywords. A quoted `"sans-serif"` is a family name (11-2).
    nonisolated static func parseFamilyList(_ value: String) -> [FamilyName] {
        var result: [FamilyName] = []
        var chars = Array(value)
        chars.append(",")
        var i = 0
        var idents: [String] = []
        var current = ""
        var quoted: String?
        func flush() {
            if !current.isEmpty { idents.append(current); current = "" }
        }
        while i < chars.count {
            let c = chars[i]
            if c == "\"" || c == "'" {
                // A string: up to the matching quote (a backslash escapes).
                var s = ""
                i += 1
                while i < chars.count, chars[i] != c {
                    if chars[i] == "\\", i + 1 < chars.count { i += 1 }
                    s.append(chars[i])
                    i += 1
                }
                quoted = s
                i += 1
                continue
            }
            if c == "," {
                flush()
                if let q = quoted {
                    if !q.isEmpty { result.append(FamilyName(name: q, unquoted: false)) }
                } else if !idents.isEmpty {
                    result.append(FamilyName(name: idents.joined(separator: " "), unquoted: true))
                }
                idents = []; quoted = nil
                i += 1
                continue
            }
            if c.isWhitespace { flush() } else { current.append(c) }
            i += 1
        }
        return result
    }

    nonisolated static func normalizedFamily(_ family: String) -> String {
        parseFamilyList(family).first?.key ?? family.lowercased()
    }

    // MARK: - Resolution

    private nonisolated static let syntheticObliqueSkew: CGFloat = tan(14 * .pi / 180)

    /// A family resolved to faces: the primary descriptor, its composite
    /// siblings (unicode-range faces of the same web family, last declared
    /// first) and what the primary needs synthesised.
    private struct FamilyChoice {
        var descriptors: [CTFontDescriptor]
        var syntheticBold: Bool
        var syntheticItalic: Bool
        /// A system-font face built through UIKit (keeps its UI usage/opsz).
        var systemFont: UIFont?
    }

    private nonisolated static func computeFace(familyList: String?, weight: Int, italic: Bool,
                                                size: CGFloat, stretch: CGFloat,
                                                synthesis: UInt8) -> ResolvedFace {
        let families = parseFamilyList(familyList ?? "")
        var choices: [FamilyChoice] = []
        for family in families {
            if let c = resolveFamily(family, weight: weight, italic: italic, stretch: stretch,
                                     synthesis: synthesis, size: size) {
                choices.append(c)
            }
        }
        if choices.isEmpty {
            // Fonts 4 §5: nothing matched → the UA default (WebKit's standard
            // font, Times on iOS — not the system font; 11-2).
            if let c = resolveFamily(FamilyName(name: "serif", unquoted: true), weight: weight,
                                     italic: italic, stretch: stretch, synthesis: synthesis, size: size) {
                choices.append(c)
            }
        }
        guard let primary = choices.first else {
            return ResolvedFace(font: UIFont.systemFont(ofSize: size, weight: uiWeight(fromCSS: weight)),
                                syntheticBoldOffset: 0)
        }

        // The cascade: the primary's composite siblings, then every later family. A system family (`-apple-system`,
        // `system-ui`, `BlinkMacSystemFont`, …) stands for the system font *and its whole cascade list* (WebKit
        // `FontCascadeDescription::effectiveFamilyAt` expands system-ui into `SystemFontDatabase::cascadeList`), so a
        // glyph SF lacks comes from the system cascade (🏆 from the UI emoji face: 17 px wide at 12 px, line height of
        // SF) before any later listed family — bootstrap's `-apple-system, …, "Apple Color Emoji"` stack drew it from
        // the listed Apple Color Emoji (16 px, a 20 px line). a page trophies, 2026-10-06.
        var cascade: [CTFontDescriptor] = Array(primary.descriptors.dropFirst())
        if let sys = primary.systemFont, choices.count > 1 {
            cascade.append(contentsOf: webFontFaceBox.defaultCascadeList(for: sys as CTFont))
        }
        for c in choices.dropFirst() {
            if let sys = c.systemFont {
                cascade.append(sys.fontDescriptor as CTFontDescriptor)
                cascade.append(contentsOf: webFontFaceBox.defaultCascadeList(for: sys as CTFont))
            } else {
                cascade.append(contentsOf: c.descriptors)
            }
        }

        var matrix = CGAffineTransform.identity
        if primary.syntheticItalic { matrix.c = syntheticObliqueSkew }

        var base: CTFontDescriptor
        if let sys = primary.systemFont {
            base = sys.fontDescriptor as CTFontDescriptor
        } else {
            base = primary.descriptors[0]
        }
        if !cascade.isEmpty {
            // Keep the platform fallback after the listed families.
            let probe = CTFontCreateWithFontDescriptor(base, size, nil)
            cascade.append(contentsOf: webFontFaceBox.defaultCascadeList(for: probe))
            base = CTFontDescriptorCreateCopyWithAttributes(
                base, [kCTFontCascadeListAttribute: cascade] as CFDictionary)
        }
        let ct: CTFont
        if primary.syntheticItalic {
            ct = CTFontCreateWithFontDescriptor(base, size, &matrix)
        } else if let sys = primary.systemFont, cascade.isEmpty {
            // Unchanged system face (keeps UIKit's own object and its opsz).
            return ResolvedFace(font: sys, syntheticBoldOffset: 0)
        } else {
            ct = CTFontCreateWithFontDescriptor(base, size, nil)
        }
        return ResolvedFace(font: ct as UIFont,
                            syntheticBoldOffset: primary.syntheticBold ? size / 36 : 0)
    }

    /// One family → its matched face(s), or nil when it names nothing usable.
    private nonisolated static func resolveFamily(_ family: FamilyName, weight: Int, italic: Bool,
                                                  stretch: CGFloat, synthesis: UInt8,
                                                  size: CGFloat) -> FamilyChoice? {
        let key = family.key

        // 1. `@font-face` families shadow everything else (Fonts 4 §5, f24).
        if let web = webFontFaceBox.webChoice(family: key, weight: weight, italic: italic,
                                              stretch: stretch, synthesis: synthesis) {
            let varied = zip(web.descriptors, web.usedWeights).map {
                variedWebDescriptor($0.0, weight: $0.1, size: size)
            }
            return FamilyChoice(descriptors: varied, syntheticBold: web.syntheticBold,
                                syntheticItalic: web.syntheticItalic, systemFont: nil)
        }

        // 2. Generic families (unquoted keywords only).
        if family.unquoted, let generic = genericFamily(key) {
            switch generic {
            case .installed(let name):
                return installedChoice(family: name, weight: weight, italic: italic,
                                       stretch: stretch, synthesis: synthesis)
            case .system(let design):
                return systemChoice(design: design, weight: weight, italic: italic, size: size)
            case .monospacedSystem:
                var f = UIFont.monospacedSystemFont(ofSize: size, weight: uiWeight(fromCSS: weight))
                if italic, let d = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(.traitItalic)) {
                    f = UIFont(descriptor: d, size: size)
                }
                return FamilyChoice(descriptors: [], syntheticBold: false, syntheticItalic: false, systemFont: f)
            }
        }

        // 3. System aliases (and the `font: -apple-system-*` text styles).
        if systemAliases.contains(key) || key.hasPrefix("uictfonttextstyle")
            || sfFamilyNames.contains(key) {
            return systemChoice(design: .default, weight: weight, italic: italic, size: size)
        }

        // 4. An installed family, matched case-insensitively.
        if let canonical = webFontFaceBox.installedFamilies()[key] {
            return installedChoice(family: canonical, weight: weight, italic: italic,
                                   stretch: stretch, synthesis: synthesis)
        }

        // 5. A PostScript name written directly ("HelveticaNeue-Bold").
        if let named = UIFont(name: family.name, size: 12) {
            // a name CoreText resolves as an alias of an installed family (iOS "Times" is Times New Roman) is that
            // family, so its bold/italic faces are matched, not synthesised (WebKit: Times 700 "To" 32.3 px at 30 px,
            // TimesNewRomanPS-BoldMT). Only a name that resolves to the family's regular upright face: a face's own
            // name ("Helvetica Neue Bold") keeps naming that face.
            let namedTraits = faceTraits(named as CTFont)
            if named.fontName.lowercased() != key, !namedTraits.italic,
               namedTraits.weight >= 400, namedTraits.weight < 500,
               let canonical = webFontFaceBox.installedFamilies()[named.familyName.lowercased()],
               let choice = installedChoice(family: canonical, weight: weight, italic: italic,
                                            stretch: stretch, synthesis: synthesis) {
                return choice
            }
            let d = CTFontDescriptorCreateWithNameAndSize(family.name as CFString, 0)
            let f = faceTraits(CTFontCreateWithFontDescriptor(d, 12, nil))
            return FamilyChoice(descriptors: [d],
                                syntheticBold: synthesis & 1 != 0 && weight >= 600 && f.weight < 600,
                                syntheticItalic: synthesis & 2 != 0 && italic && !f.italic,
                                systemFont: nil)
        }

        // 6. Unknown, or a web face still downloading: next family (`swap`).
        return nil
    }

    private enum Generic {
        case installed(String)
        case system(UIFontDescriptor.SystemDesign)
        case monospacedSystem
    }

    /// Fonts 4 §2.1.1 generic families as WebKit iOS maps them.
    private nonisolated static func genericFamily(_ key: String) -> Generic? {
        switch key {
        case "serif", "-webkit-standard", "-webkit-body": return .installed("Times New Roman")
        case "sans-serif": return .installed("Helvetica")       // WebKit iOS: Helvetica (11-1)
        case "monospace": return .installed("Courier")           // bold/oblique faces too (11-31)
        // `monospace` under a Latin-script `lang` (`ResolvedStyle.latinMonospaceToken`): WebKit iOS picks Menlo there
        // (16 px: advance 9.633, content 19 — a table-layout site's search field 29 tall).
        case ResolvedStyle.latinMonospaceToken: return .installed("Menlo")
        case "cursive": return .installed("Snell Roundhand")
        case "fantasy": return .installed("Papyrus")
        case "math": return .installed("STIX Two Math")          // 11-4: S 154.0, line 21
        case "emoji": return .installed("Apple Color Emoji")
        case "system-ui", "-apple-system", "ui-sans-serif": return .system(.default)
        case "ui-serif": return .system(.serif)
        case "ui-rounded": return .system(.rounded)
        case "ui-monospace": return .monospacedSystem           // SF Mono (11-4)
        default: return nil
        }
    }

    /// A variable web face at the used weight and size. Fonts 4 §7.2 step 2 / §4.2: the `font-weight` of the element,
    /// clamped to the `@font-face` rule's `font-weight` range, sets the `wght` axis (WebKit `preparePlatformFont`);
    /// `font-optical-sizing: auto` (§6.11, the initial value) sets `opsz` to the font size in px, as WebKit does. A
    /// descriptor made from font data carries no variation, and iOS CoreText then does not use the `fvar` default: a
    /// brand variable font (`wght` 1…400, default 400, `font-weight: 342`) painted at wght 1 and a brand variable font
    /// (`font-weight: 400 700`) at 400 for every weight.
    nonisolated static func variedWebDescriptor(_ d: CTFontDescriptor, weight: CGFloat,
                                                size: CGFloat) -> CTFontDescriptor {
        let probe = CTFontCreateWithFontDescriptor(d, 12, nil)
        guard let axes = CTFontCopyVariationAxes(probe) as? [[CFString: Any]], !axes.isEmpty else { return d }
        var out = d
        for axis in axes {
            guard let id = (axis[kCTFontVariationAxisIdentifierKey] as? NSNumber)?.uint32Value else { continue }
            switch id {
            case 0x7767_6874:   // 'wght'
                out = CTFontDescriptorCreateCopyWithVariation(out, NSNumber(value: id), weight)
            case 0x6F70_737A:   // 'opsz'
                if size > 0 { out = CTFontDescriptorCreateCopyWithVariation(out, NSNumber(value: id), size) }
            default:
                break
            }
        }
        return out
    }

    /// The system face at a CSS weight. SF is a variable font whose `wght`
    /// axis *is* the CSS weight — WebKit's system-ui 100…900 widths are the
    /// axis values exactly (14 px "Hamburgefonstiv" 107.81 108.89 … 126.03),
    /// not the nine UIKit weight buckets (ultraLight 107.06, black 129.02).
    private nonisolated static func systemChoice(design: UIFontDescriptor.SystemDesign, weight: Int,
                                                 italic: Bool, size: CGFloat) -> FamilyChoice {
        // Perf fix (font cache): the system face does not depend on the page's
        // web fonts, so it survives the face cache's invalidation on every
        // `@font-face` arrival (each rebuild made a new `wght` instance, whose
        // first use re-opens the font file).
        let key = SystemChoiceKey(design: design.rawValue, weight: weight, italic: italic, size: size)
        if let font = webFontFaceBox.cachedSystemFont(key) {
            return FamilyChoice(descriptors: [], syntheticBold: false, syntheticItalic: false, systemFont: font)
        }
        let choice = uncachedSystemChoice(design: design, weight: weight, italic: italic, size: size)
        if let font = choice.systemFont { webFontFaceBox.storeSystemFont(font, for: key) }
        return choice
    }

    private nonisolated static func uncachedSystemChoice(design: UIFontDescriptor.SystemDesign, weight: Int,
                                                         italic: Bool, size: CGFloat) -> FamilyChoice {
        var font = UIFont.systemFont(ofSize: size, weight: uiWeight(fromCSS: weight))
        var descriptor = font.fontDescriptor
        if design != .default, let d = descriptor.withDesign(design) { descriptor = d }
        // `withSymbolicTraits` *replaces* the traits, so `.traitItalic` alone dropped the bold of `systemFont(weight:
        // .bold)` — system-ui 700 italic came out regular italic (a reference site's portal link 191.9 vs 206.1 px).
        if italic, let d = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic)) { descriptor = d }
        // every weight but 400/700 sets the axis. UIKit's `.medium` / `.semibold` instances are not wght 500 / 600 (at
        // 28 px "named re-export with rename": 500 was 1.0 px wider and 600 1.1 px narrower than WebKit, which uses the
        // axis value).
        if weight != 400 && weight != 700 {
            let wght = NSNumber(value: 0x77676874)   // 'wght'
            let varied = CTFontDescriptorCreateCopyWithVariation(descriptor as CTFontDescriptor, wght,
                                                                 CGFloat(weight))
            descriptor = varied as UIFontDescriptor
        }
        font = UIFont(descriptor: descriptor, size: size)
        return FamilyChoice(descriptors: [], syntheticBold: false, syntheticItalic: false, systemFont: font)
    }

    /// §5.2 over an installed family's faces.
    private nonisolated static func installedChoice(family: String, weight: Int, italic: Bool,
                                                    stretch: CGFloat, synthesis: UInt8) -> FamilyChoice? {
        let faces = webFontFaceBox.installedFaces(family: family)
        guard !faces.isEmpty else { return nil }
        let keys = faces.map { FaceKey(weightLo: $0.weight, weightHi: $0.weight,
                                       stretchLo: $0.stretch, stretchHi: $0.stretch, italic: $0.italic) }
        guard let best = matchFaces(keys, weight: CGFloat(weight), italic: italic, stretch: stretch).first
        else { return nil }
        let face = faces[best]
        return FamilyChoice(descriptors: [face.descriptor],
                            syntheticBold: synthesis & 1 != 0 && weight >= 600 && face.weight < 600,
                            syntheticItalic: synthesis & 2 != 0 && italic && !face.italic,
                            systemFont: nil)
    }

    // MARK: - Fonts 4 §5.2 matching

    struct FaceKey {
        let weightLo: CGFloat, weightHi: CGFloat
        let stretchLo: CGFloat, stretchHi: CGFloat
        let italic: Bool
    }

    /// Fonts 4 §5.2 steps 4a-4c: narrow the faces by `font-stretch`, then by
    /// `font-style`, then by `font-weight`, each time keeping the faces whose
    /// value is the best by the spec's preference order. Returns the indices
    /// of the faces left (declaration order).
    nonisolated static func matchFaces(_ faces: [FaceKey], weight: CGFloat, italic: Bool,
                                       stretch: CGFloat) -> [Int] {
        var pool = Array(faces.indices)
        guard !pool.isEmpty else { return [] }

        // 4a font-stretch: ≤ 100 % narrower first (closest), then wider; > 100 % the reverse.
        func stretchKey(_ f: FaceKey) -> (Int, CGFloat) {
            if f.stretchLo <= stretch && stretch <= f.stretchHi { return (0, 0) }
            if stretch <= 100 {
                return f.stretchHi < stretch ? (1, stretch - f.stretchHi) : (2, f.stretchLo - stretch)
            }
            return f.stretchLo > stretch ? (1, f.stretchLo - stretch) : (2, stretch - f.stretchHi)
        }
        pool = bestBy(pool, faces, stretchKey)

        // 4b font-style: italic/oblique prefer the slanted faces, normal the upright ones.
        let sameStyle = pool.filter { faces[$0].italic == italic }
        if !sameStyle.isEmpty { pool = sameStyle }

        // 4c font-weight.
        func weightKey(_ f: FaceKey) -> (Int, CGFloat) {
            if f.weightLo <= weight && weight <= f.weightHi { return (0, 0) }
            if weight >= 400 && weight <= 500 {
                if f.weightLo > weight && f.weightLo <= 500 { return (1, f.weightLo - weight) }
                if f.weightHi < weight { return (2, weight - f.weightHi) }
                return (3, f.weightLo - weight)
            }
            if weight < 400 {
                return f.weightHi < weight ? (1, weight - f.weightHi) : (2, f.weightLo - weight)
            }
            return f.weightLo > weight ? (1, f.weightLo - weight) : (2, weight - f.weightHi)
        }
        return bestBy(pool, faces, weightKey)
    }

    private nonisolated static func bestBy(_ pool: [Int], _ faces: [FaceKey],
                                           _ key: (FaceKey) -> (Int, CGFloat)) -> [Int] {
        var best: (Int, CGFloat)?
        var out: [Int] = []
        for i in pool {
            let k = key(faces[i])
            if let b = best {
                if k.0 < b.0 || (k.0 == b.0 && k.1 < b.1 - 0.001) {
                    best = k; out = [i]
                } else if k.0 == b.0 && abs(k.1 - b.1) <= 0.001 {
                    out.append(i)
                }
            } else {
                best = k; out = [i]
            }
        }
        return out
    }

    /// CSS weight / stretch / slant of an installed face: OS/2 `usWeightClass`
    /// and `usWidthClass` when present, else CoreText's normalised traits.
    nonisolated static func faceTraits(_ font: CTFont) -> (weight: CGFloat, stretch: CGFloat, italic: Bool) {
        var weight: CGFloat?
        var stretch: CGFloat?
        if let os2 = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?, os2.count >= 8 {
            let w = Int(os2[os2.startIndex + 4]) << 8 | Int(os2[os2.startIndex + 5])
            let wd = Int(os2[os2.startIndex + 6]) << 8 | Int(os2[os2.startIndex + 7])
            if (1...1000).contains(w) { weight = CGFloat(w) }
            let widths: [CGFloat] = [50, 62.5, 75, 87.5, 100, 112.5, 125, 150, 200]
            if (1...9).contains(wd) { stretch = widths[wd - 1] }
        }
        let traits = CTFontCopyTraits(font) as NSDictionary
        if weight == nil {
            let t = CGFloat((traits[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0)
            let anchors: [(CGFloat, CGFloat)] = [(-1, 1), (-0.8, 100), (-0.6, 200), (-0.4, 300), (0, 400),
                                                 (0.23, 500), (0.3, 600), (0.4, 700), (0.56, 800),
                                                 (0.62, 900), (1, 1000)]
            var w: CGFloat = 400
            for k in 1..<anchors.count where t <= anchors[k].0 {
                let (t0, w0) = anchors[k - 1], (t1, w1) = anchors[k]
                w = w0 + (t - t0) / max(0.0001, t1 - t0) * (w1 - w0)
                break
            }
            weight = w.rounded()
        }
        if stretch == nil {
            let t = CGFloat((traits[kCTFontWidthTrait] as? NSNumber)?.doubleValue ?? 0)
            stretch = max(50, min(200, 100 + t * 125))
        }
        let symbolic = (traits[kCTFontSymbolicTrait] as? NSNumber)?.uint32Value ?? 0
        let slant = (traits[kCTFontSlantTrait] as? NSNumber)?.doubleValue ?? 0
        let italic = symbolic & CTFontSymbolicTraits.traitItalic.rawValue != 0 || abs(slant) > 0.01
        return (weight ?? 400, stretch ?? 100, italic)
    }

    // MARK: - Download + CoreText

    /// Fonts 4 §4.3: the `src` list in order, minus sources whose `format()`
    /// hint names a format CoreText cannot read (`format("bogus")` is skipped,
    /// f17). A source without a hint is tried.
    private nonisolated static func usableSources(for face: CSSFontFace) -> [CSSFontFaceSource] {
        let supported: Set<String> = [
            "truetype", "opentype", "woff", "woff2", "collection",
            "truetype-variations", "opentype-variations", "woff-variations", "woff2-variations",
        ]
        return face.sources.filter { src in
            if let fmt = src.format?.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")).lowercased(),
               !fmt.isEmpty {
                return supported.contains(fmt)
            }
            let ext = (URL(string: src.url)?.pathExtension ?? "").lowercased()
            return !(ext == "svg" || ext == "eot")
        }
    }

    /// Loads `urls[0]` for `face` (or reuses it when another rule already
    /// loaded / is loading that file — 11-11), falling through the rest.
    private func startNextSource(face: CSSFontFace, order: Int, urls: [URL], referer: URL?) {
        guard let url = urls.first else {
            let id = Self.loadIdentity(face, at: order)
            cssFontLoadStates.withLock { $0[id] = .error }
            return
        }
        let key = url.absoluteString
        let rest = Array(urls.dropFirst())
        if failedSources.contains(key) {
            startNextSource(face: face, order: order, urls: rest, referer: referer)
            return
        }
        if let descriptors = loadedSources[key] {
            for d in descriptors { addEntry(face: face, order: order, descriptor: d) }
            scheduleRelayout()
            return
        }
        if waitingFaces[key] != nil {
            waitingFaces[key]?.append((face, order, rest))
            return
        }
        waitingFaces[key] = [(face, order, rest)]
        let epoch = loadEpoch
        Task { [weak self] in
            await self?.fetch(url: url, referer: referer, epoch: epoch)
        }
    }

    /// `Caches/WebFonts`, byte-budgeted with LRU eviction (perf fix,
    /// persistent caches): 64 MB on iOS, 8 MB on watchOS
    /// (`HYDRADOM_WEBFONT_CACHE_MB`). It used to grow without bound (120 MB, 1 500
    /// files on the test simulator).
    nonisolated static let cacheBudgetBytes = DiskCacheBudget.bytes(env: "HYDRADOM_WEBFONT_CACHE_MB", iOS: 64, watch: 8)

    private static let cacheDirectory: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = caches.appendingPathComponent("WebFonts", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        DiskCacheBudget.enforceSoon(dir, budgetBytes: cacheBudgetBytes)
        return dir
    }()

    private static func cacheFileName(for url: URL) -> String {
        let digest = Insecure.MD5.hash(data: Data(url.absoluteString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        var ext = url.pathExtension.lowercased()
        if ext.isEmpty || ext.count > 5 { ext = "font" }
        return "\(hex).\(ext)"
    }

    private func fetch(url: URL, referer: URL?, epoch: Int) async {
        let key = url.absoluteString
        var descriptors: [CTFontDescriptor]?
        if let dir = Self.cacheDirectory {
            let fileURL = dir.appendingPathComponent(Self.cacheFileName(for: url))
            // Local files and `data:` URLs are read as they are: caching them only copies them (which grew this cache
            // to gigabytes).
            let cacheable = !(url.isFileURL || url.scheme?.lowercased() == "data")
            var data: Data? = cacheable && FileManager.default.fileExists(atPath: fileURL.path)
                ? try? Data(contentsOf: fileURL) : nil
            if data != nil { DiskCacheBudget.touch(fileURL) }
            if data == nil {
                do {
                    let fetched = try await HTMLFetcher().fetchData(
                        url: url,
                        referer: referer,
                        acceptHeader: "font/woff2,font/woff,font/ttf,*/*;q=0.8"
                    )
                    guard fetched.count > 64 else { throw HTMLFetchError.decodingError }
                    if cacheable {
                        try? fetched.write(to: fileURL, options: .atomic)
                        DiskCacheBudget.enforceSoon(dir, budgetBytes: Self.cacheBudgetBytes)
                    }
                    data = fetched
                } catch {
                    Self.log.error("web font fetch failed \(key, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
            if let data {
                descriptors = Self.fontDescriptors(data: data, fileURL: fileURL)
                if descriptors == nil, cacheable { try? FileManager.default.removeItem(at: fileURL) }
            }
        }

        guard epoch == loadEpoch else { return }
        let waiting = waitingFaces.removeValue(forKey: key) ?? []
        guard let descriptors, !descriptors.isEmpty else {
            Self.log.error("web font unusable \(key, privacy: .public)")
            failedSources.insert(key)
            for w in waiting { startNextSource(face: w.face, order: w.order, urls: w.rest, referer: referer) }
            return
        }
        loadedSources[key] = descriptors
        for w in waiting {
            for d in descriptors { addEntry(face: w.face, order: w.order, descriptor: d) }
        }
        Self.log.info("web font loaded \(key, privacy: .public) for \(waiting.map(\.face.family).joined(separator: ","), privacy: .public)")
        scheduleRelayout()
    }

    /// The faces in a font file, **unregistered** (11-12): a descriptor made
    /// from the data names that data, whatever PostScript name it shares with
    /// a face already in use.
    nonisolated static func fontDescriptors(data: Data, fileURL: URL) -> [CTFontDescriptor]? {
        if let d = CTFontManagerCreateFontDescriptorFromData(data as CFData) {
            // A collection (TTC) holds several faces; the data call returns
            // the first, the URL call all of them.
            if let all = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
               all.count > 1 {
                return all
            }
            return [d]
        }
        guard let provider = CGDataProvider(data: data as CFData), let cg = CGFont(provider) else { return nil }
        let font = CTFontCreateWithGraphicsFont(cg, 12, nil, nil)
        return [CTFontCopyFontDescriptor(font)]
    }

    // MARK: - Bookkeeping

    private func addEntry(face: CSSFontFace, order: Int, descriptor: CTFontDescriptor) {
        knownFamilies.insert(Self.normalizedFamily(face.family))
        if webFontFaceBox.add(family: Self.normalizedFamily(face.family), weightRange: face.weightRange,
                              italic: face.style != "normal", order: order, descriptor: descriptor) {
            generation += 1
            webFontFaceBox.recheckUsed(family: Self.normalizedFamily(face.family))
        }
        let id = Self.loadIdentity(face, at: order)
        cssFontLoadStates.withLock { $0[id] = .loaded }
    }

    /// Coalesces a burst of font arrivals into one relayout.
    private func scheduleRelayout() {
        guard !relayoutScheduled else { return }
        relayoutScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard let self else { return }
            self.relayoutScheduled = false
            self.fontDidLoad?()
        }
    }
}

// MARK: - Off-main-actor face storage

/// One `@font-face` rule's face.
private struct WebFontEntry: @unchecked Sendable {
    let family: String          // normalised CSS family
    let weightRange: ClosedRange<Int>
    let italic: Bool
    /// Declaration order (Fonts 4 §4.5: the last declared face is tried first).
    let order: Int
    let descriptor: CTFontDescriptor
}

/// An installed face of a family, with its CSS descriptors.
private struct InstalledFace: @unchecked Sendable {
    let descriptor: CTFontDescriptor
    let weight: CGFloat
    let stretch: CGFloat
    let italic: Bool
}

private struct SystemChoiceKey: Hashable {
    let design: String
    let weight: Int
    let italic: Bool
    let size: CGFloat
}

private struct FaceCacheKey: Hashable {
    let list: String
    let weight: Int
    let italic: Bool
    let size: CGFloat
    let stretch: CGFloat
    let synthesis: UInt8
}

/// Lock-protected mirror of the registered faces + resolution caches.
///
/// `WebFontRegistry` is `@MainActor` (it owns downloads and the relayout hook),
/// but font *resolution* has to work on the layout thread so measurement and
/// paint agree. Everything the resolver reads lives here.
private final class WebFontFaceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [WebFontEntry] = []
    private var installed: [String: String]?
    private var installedFaceCache: [String: [InstalledFace]] = [:]
    private var faceCache: [FaceCacheKey: WebFontRegistry.ResolvedFace] = [:]

    /// Returns true when this is a new mapping (the caller bumps `generation`).
    func add(family: String, weightRange: ClosedRange<Int>, italic: Bool, order: Int,
             descriptor: CTFontDescriptor) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if entries.contains(where: {
            $0.family == family && $0.weightRange == weightRange && $0.italic == italic
                && $0.order == order && CFEqual($0.descriptor, descriptor)
        }) { return false }
        entries.append(WebFontEntry(family: family, weightRange: weightRange, italic: italic,
                                    order: order, descriptor: descriptor))
        faceCache.removeAll()
        addEpoch += 1
        return true
    }

    /// The faces of a script-made `FontFace` that left `document.fonts`.
    func remove(order: Int) {
        lock.lock()
        entries.removeAll { $0.order == order }
        faceCache.removeAll()
        addEpoch += 1
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        entries.removeAll()
        declared.removeAll()
        faceCache.removeAll()
        usedChoices.removeAll()
        addEpoch += 1
        layoutEpoch += 1
        lock.unlock()
    }

    // MARK: Used resolutions (perf fix: incremental layout fallbacks)

    /// A resolution without its size: which faces a family list picks does not
    /// depend on it.
    private struct UsedKey: Hashable {
        let list: String
        let weight: Int
        let italic: Bool
        let stretch: CGFloat
        let synthesis: UInt8
    }
    /// Per resolved (list, weight, style, stretch, synthesis): the web choice
    /// each family of the list had (`choiceSignature`).
    private var usedChoices: [UsedKey: [String: [Int]]] = [:]
    /// Bumped by every `add`, and by `recheckUsed` when a used choice moved.
    private var addEpoch = 0
    private var layoutEpoch = 0

    func currentAddEpoch() -> Int {
        lock.lock(); defer { lock.unlock() }
        return addEpoch
    }

    func currentLayoutEpoch() -> Int {
        lock.lock(); defer { lock.unlock() }
        return layoutEpoch
    }

    /// The web faces `webChoice` picks for a family (descriptor identities and
    /// synthesis), `[]` when it has none.
    private func choiceSignature(family: String, key: UsedKey) -> [Int] {
        guard let c = webChoice(family: family, weight: key.weight, italic: key.italic,
                                stretch: key.stretch, synthesis: key.synthesis) else { return [] }
        var sig = c.descriptors.map { Int(bitPattern: Unmanaged.passUnretained($0).toOpaque()) }
        sig.append((c.syntheticBold ? 1 : 0) | (c.syntheticItalic ? 2 : 0))
        return sig
    }

    /// A resolution was computed (a face-cache miss): remember what its web
    /// families picked. A face that registered while it was being computed may
    /// or may not be in it: count that as a change.
    func noteUsed(_ faceKey: FaceCacheKey, addEpochAtResolve: Int) {
        let key = UsedKey(list: faceKey.list, weight: faceKey.weight, italic: faceKey.italic,
                          stretch: faceKey.stretch, synthesis: faceKey.synthesis)
        lock.lock()
        let known = usedChoices[key] != nil
        let raced = addEpoch != addEpochAtResolve
        lock.unlock()
        if known && !raced { return }
        var sigs: [String: [Int]] = [:]
        for family in WebFontRegistry.parseFamilyList(key.list) {
            sigs[family.key] = choiceSignature(family: family.key, key: key)
        }
        lock.lock()
        if raced { layoutEpoch += 1 }
        usedChoices[key] = sigs
        lock.unlock()
    }

    /// A face of `family` registered: did it change a used choice?
    func recheckUsed(family: String) {
        lock.lock()
        let affected = usedChoices.filter { $0.value[family] != nil }
        lock.unlock()
        var changed = false
        var updates: [UsedKey: [Int]] = [:]
        for (key, sigs) in affected {
            let now = choiceSignature(family: family, key: key)
            if now != sigs[family] { changed = true; updates[key] = now }
        }
        lock.lock()
        for (key, sig) in updates { usedChoices[key]?[family] = sig }
        if changed { layoutEpoch += 1 }
        lock.unlock()
    }

    /// Families some `@font-face` rule declares (loaded or not).
    private var declared: Set<String> = []

    func declare(_ family: String) {
        lock.lock()
        if declared.insert(family).inserted { faceCache.removeAll() }
        lock.unlock()
    }

    // MARK: Page-independent caches (perf fix: font cache)
    //
    // Kept across `@font-face` arrivals and page resets: they depend on the
    // installed fonts only. Bounded (cleared when full).

    private var systemFonts: [SystemChoiceKey: UIFont] = [:]
    private var cascadeLists: [String: [CTFontDescriptor]] = [:]

    func cachedSystemFont(_ key: SystemChoiceKey) -> UIFont? {
        guard Self.fontCachesEnabled else { return nil }
        lock.lock(); defer { lock.unlock() }
        return systemFonts[key]
    }

    func storeSystemFont(_ font: UIFont, for key: SystemChoiceKey) {
        guard Self.fontCachesEnabled else { return }
        lock.lock()
        if systemFonts.count > 1024 { systemFonts.removeAll() }
        systemFonts[key] = font
        lock.unlock()
    }

    /// `CTFontCopyDefaultCascadeListForLanguages` (the platform fallback list) per face — a descriptor match over the
    /// installed fonts that re-opened font files each time (a product site: 68 ms in layout).
    func defaultCascadeList(for font: CTFont) -> [CTFontDescriptor] {
        guard Self.fontCachesEnabled else {
            return CTFontCopyDefaultCascadeListForLanguages(font, nil) as? [CTFontDescriptor] ?? []
        }
        let url = (CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL)?.absoluteString ?? ""
        // Size-independent: the list is descriptors without a size (the cascade
        // takes the primary's), so one entry serves every size of the face.
        let key = "\(CTFontCopyPostScriptName(font) as String)|\(url)"
        lock.lock()
        if let hit = cascadeLists[key] { lock.unlock(); return hit }
        lock.unlock()
        let list = CTFontCopyDefaultCascadeListForLanguages(font, nil) as? [CTFontDescriptor] ?? []
        lock.lock()
        if cascadeLists.count > 512 { cascadeLists.removeAll() }
        cascadeLists[key] = list
        lock.unlock()
        return list
    }

    /// `HYDRADOM_FONT_CACHE=0` bypasses the page-independent caches (A/B).
    static let fontCachesEnabled = ProcessInfo.processInfo.environment["HYDRADOM_FONT_CACHE"] != "0"

    func cachedFace(_ key: FaceCacheKey) -> WebFontRegistry.ResolvedFace? {
        lock.lock()
        defer { lock.unlock() }
        return faceCache[key]
    }

    func storeFace(_ face: WebFontRegistry.ResolvedFace, for key: FaceCacheKey) {
        lock.lock()
        if faceCache.count > 4096 { faceCache.removeAll() }
        faceCache[key] = face
        lock.unlock()
    }

    /// §5.2 over a web family's faces; the faces left over (same
    /// descriptors, e.g. unicode-range subsets) form a composite font, the
    /// last declared first (Fonts 4 §4.5).
    fileprivate func webChoice(family: String, weight: Int, italic: Bool, stretch: CGFloat,
                               synthesis: UInt8) -> WebFontRegistry.FamilyChoicePublic? {
        lock.lock()
        let candidates = entries.filter { $0.family == family }
        lock.unlock()
        guard !candidates.isEmpty else { return nil }
        let keys = candidates.map {
            WebFontRegistry.FaceKey(weightLo: CGFloat($0.weightRange.lowerBound),
                                    weightHi: CGFloat($0.weightRange.upperBound),
                                    stretchLo: 100, stretchHi: 100, italic: $0.italic)
        }
        let best = WebFontRegistry.matchFaces(keys, weight: CGFloat(weight), italic: italic, stretch: stretch)
        guard let first = best.first else { return nil }
        let chosen = best.map { candidates[$0] }.sorted { $0.order > $1.order }
        let face = candidates[first]
        return WebFontRegistry.FamilyChoicePublic(
            descriptors: chosen.map(\.descriptor),
            usedWeights: chosen.map {
                CGFloat(min(max(weight, $0.weightRange.lowerBound), $0.weightRange.upperBound))
            },
            syntheticBold: synthesis & 1 != 0 && weight >= 600 && face.weightRange.upperBound < 600,
            syntheticItalic: synthesis & 2 != 0 && italic && !face.italic)
    }

    /// Lowercased installed-family name -> canonical name, built once.
    func installedFamilies() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        if let installed { return installed }
        var map: [String: String] = [:]
        for name in UIFont.familyNames { map[name.lowercased()] = name }
        installed = map
        return map
    }

    /// The faces of an installed family with their CSS descriptors, built once.
    func installedFaces(family: String) -> [InstalledFace] {
        lock.lock()
        if let cached = installedFaceCache[family] { lock.unlock(); return cached }
        lock.unlock()
        var faces: [InstalledFace] = []
        for name in UIFont.fontNames(forFamilyName: family) {
            let d = CTFontDescriptorCreateWithNameAndSize(name as CFString, 0)
            let t = WebFontRegistry.faceTraits(CTFontCreateWithFontDescriptor(d, 12, nil))
            faces.append(InstalledFace(descriptor: d, weight: t.weight, stretch: t.stretch, italic: t.italic))
        }
        lock.lock()
        installedFaceCache[family] = faces
        lock.unlock()
        return faces
    }
}

extension WebFontRegistry {
    /// `FamilyChoice` as the face box builds it for a web family.
    fileprivate struct FamilyChoicePublic {
        let descriptors: [CTFontDescriptor]
        /// Per descriptor: the weight clamped to its `@font-face` range (the `wght` it is used at).
        let usedWeights: [CGFloat]
        let syntheticBold: Bool
        let syntheticItalic: Bool
    }
}

private let webFontFaceBox = WebFontFaceBox()

#endif
