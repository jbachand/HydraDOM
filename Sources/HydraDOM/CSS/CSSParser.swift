import Foundation

/// Mutable side-channel for at-rules collected while parsing one stylesheet.
/// A reference type so nested `parseRules` calls (media, supports, nesting) share it.
nonisolated final class CSSParseContext {
    var fontFaces: [CSSFontFace] = []
    var keyframes: [CSSKeyframes] = []
    /// `@property` rules, registered by `CSSParser.parse` (replayed on a cache hit).
    var propertyRegistrations: [CSSRegisteredProperty] = []
}

/// Parses CSS source text into a stylesheet of rules. `nonisolated` (perf fix,
/// style off the main thread): stylesheets parse on the cooperative pool.
nonisolated public struct CSSParser: Sendable {

    /// Parse CSS text (from a `<style>` block) into a stylesheet.
    ///
    /// `@font-face` and `@keyframes` rules are returned on the sheet *and* registered
    /// with `CSSAtRuleRegistry.shared`, so callers that re-wrap the rules still expose
    /// web fonts and animations to the renderer.
    ///
    /// Parsed once per (text, sheet URL, quirks mode): `CSSParsedSheetCache`
    /// (perf fix) hands every later caller the same immutable sheet and replays
    /// the parse's registrations, which the registries lose on page teardown.
    public static func parse(_ css: String, sourceURL: URL? = nil) -> CSSStyleSheet {
        let perfStart = PerfTrace.enabled ? CFAbsoluteTimeGetCurrent() : 0
        defer { if PerfTrace.enabled { PerfTrace.count("css.parser.parse", ms: (CFAbsoluteTimeGetCurrent() - perfStart) * 1000) } }
        let key = CSSParsedSheetCache.Key(text: css, sourceURL: sourceURL?.absoluteString ?? "",
                                          quirks: CSSValueParser.documentQuirksMode)
        let entry = CSSParsedSheetCache.shared.entry(for: key) { parseUncached(css, sourceURL: sourceURL) }
        for registration in entry.propertyRegistrations {
            CSSPropertyRegistry.shared.register(registration)
        }
        CSSAtRuleRegistry.shared.register(fontFaces: entry.sheet.fontFaces)
        CSSAtRuleRegistry.shared.register(keyframes: entry.sheet.keyframes)
        return entry.sheet
    }

    private static func parseUncached(_ css: String, sourceURL: URL?) -> CSSParsedSheetCache.Entry {
        let context = CSSParseContext()
        var rules = parseRules(css, mediaQueries: [], context: context)
        // CSS Values §3.3: a relative `url()` in a stylesheet resolves against the *stylesheet's* URL, not the
        // document's. Rewriting them here fixes every consumer at once (`background-image`, `mask-image`,
        // `list-style-image`, `cursor`, `border-image`, …). a table-layout site' 30 vote arrows are `url(triangle.svg)`
        // inside `r/news.css`, which the renderer was resolving against `…/a table-layout site/index.html` and never
        // finding.
        if let sourceURL {
            rules = rules.map { rule in
                guard rule.declarations.contains(where: { $0.value.range(of: "url(", options: .caseInsensitive) != nil }) else {
                    return rule
                }
                return CSSRule(
                    selectorList: rule.selectorList,
                    declarations: rule.declarations.map { decl in
                        CSSDeclaration(
                            property: decl.property,
                            value: absolutizeURLs(in: decl.value, base: sourceURL),
                            isImportant: decl.isImportant
                        )
                    },
                    mediaQueries: rule.mediaQueries,
                    sourceOrder: rule.sourceOrder
                )
            }
        }
        let faces = sourceURL == nil ? context.fontFaces : context.fontFaces.map { $0.withSheetURL(sourceURL) }
        return CSSParsedSheetCache.Entry(
            sheet: CSSStyleSheet(rules: rules, fontFaces: faces, keyframes: context.keyframes),
            propertyRegistrations: context.propertyRegistrations)
    }

    /// Rewrites every relative `url(...)` in a declaration value to an absolute
    /// URL against `base`. `data:`, `#fragment` and already-absolute URLs are
    /// left alone.
    static func absolutizeURLs(in value: String, base: URL) -> String {
        var out = ""
        var rest = Substring(value)
        while let open = rest.range(of: "url(", options: .caseInsensitive) {
            guard let close = rest[open.upperBound...].firstIndex(of: ")") else { break }
            out += rest[rest.startIndex..<open.upperBound]
            let inner = rest[open.upperBound..<close]
            let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            var quote = ""
            var raw = trimmed
            if let first = trimmed.first, first == "\"" || first == "'" {
                quote = String(first)
                raw = String(trimmed.dropFirst().dropLast())
            }
            let lower = raw.lowercased()
            let isAbsolute = lower.hasPrefix("data:") || lower.hasPrefix("#")
                || lower.hasPrefix("http://") || lower.hasPrefix("https://")
                || lower.hasPrefix("file://") || lower.hasPrefix("blob:")
                || lower.hasPrefix("//")
            if raw.isEmpty || isAbsolute {
                out += inner
            } else if let resolved = URL(string: raw, relativeTo: base)?.absoluteURL {
                out += quote + resolved.absoluteString + quote
            } else {
                out += inner
            }
            out += ")"
            rest = rest[rest.index(after: close)...]
        }
        out += rest
        return out
    }

    /// Log-once bookkeeping for at-rules whose bodies we apply unconditionally.
    private static let unconditionalAtRuleLogLock = NSLock()
    nonisolated(unsafe) private static var loggedUnconditionalAtRules: Set<String> = []

    private static func logUnconditionalAtRuleOnce(_ name: String) {
        unconditionalAtRuleLogLock.lock()
        let inserted = loggedUnconditionalAtRules.insert(name).inserted
        unconditionalAtRuleLogLock.unlock()
        if inserted {
            print("[CSS] @\(name) bodies are applied unconditionally (prelude not evaluated)")
        }
    }

    private static func parseRules(_ css: String, mediaQueries: [CSSMediaQuery], context: CSSParseContext) -> [CSSRule] {
        var rules: [CSSRule] = []
        let chars = Array(css)
        var pos = 0

        while pos < chars.count {
            skipWhitespace(chars, &pos)
            guard pos < chars.count else { break }

            // Skip comments
            if pos + 1 < chars.count && chars[pos] == "/" && chars[pos + 1] == "*" {
                pos += 2
                while pos + 1 < chars.count {
                    if chars[pos] == "*" && chars[pos + 1] == "/" {
                        pos += 2
                        break
                    }
                    pos += 1
                }
                continue
            }

            // Parse supported @-rules; skip unsupported ones.
            if chars[pos] == "@" {
                if parseMediaAtRule(chars, &pos, activeMediaQueries: mediaQueries, outputRules: &rules, context: context) {
                    continue
                }
                if parseSupportsAtRule(chars, &pos, activeMediaQueries: mediaQueries, outputRules: &rules, context: context) {
                    continue
                }
                if parseNestedAtRule(chars, &pos, ruleName: "layer", activeMediaQueries: mediaQueries, outputRules: &rules, context: context) {
                    continue
                }
                if parseNestedAtRule(chars, &pos, ruleName: "container", activeMediaQueries: mediaQueries, outputRules: &rules, context: context) {
                    continue
                }
                if parseFontFaceAtRule(chars, &pos, context: context) {
                    continue
                }
                if parseKeyframesAtRule(chars, &pos, context: context) {
                    continue
                }
                if parsePropertyAtRule(chars, &pos, context: context) {
                    continue
                }
                skipAtRule(chars, &pos)
                continue
            }

            // Parse selector (everything before '{')
            let selectorStart = pos
            var braceDepth = 0
            while pos < chars.count {
                if chars[pos] == "{" {
                    break
                }
                pos += 1
            }
            let selectorString = String(chars[selectorStart..<pos]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard pos < chars.count else { break }
            pos += 1 // skip '{'

            // Parse declarations (everything before '}')
            let declStart = pos
            braceDepth = 1
            while pos < chars.count && braceDepth > 0 {
                if chars[pos] == "{" { braceDepth += 1 }
                if chars[pos] == "}" { braceDepth -= 1 }
                if braceDepth > 0 { pos += 1 }
            }
            let declString = String(chars[declStart..<pos]).trimmingCharacters(in: .whitespacesAndNewlines)
            if pos < chars.count { pos += 1 } // skip '}'

            guard !selectorString.isEmpty else { continue }

            // Separate plain declarations from nested rules (CSS Nesting support).
            let (plainDeclString, nestedBlocks) = separateNestedBlocks(declString)

            let selectorList = CSSSelectorParser.parse(selectorString)
            let declarations = parseDeclarations(plainDeclString)

            if !selectorList.selectors.isEmpty && !declarations.isEmpty
                && selectorListIsValid(selectorList) {
                rules.append(CSSRule(
                    selectorList: selectorList,
                    declarations: declarations,
                    mediaQueries: mediaQueries
                ))
            }

            // Process nested rules: `& .child { ... }` or `.child { ... }` inside a parent rule.
            for (nestedSelector, nestedBody) in nestedBlocks {
                let trimmedNested = nestedSelector.trimmingCharacters(in: .whitespacesAndNewlines)

                // Handle @media nested inside a rule (e.g., `.parent { @media (...) { ... } }`)
                if trimmedNested.hasPrefix("@") {
                    // Reconstruct the @-rule with parent selector prepended to inner rules
                    let reparented = reparentNestedCSS(parentSelector: selectorString, cssBody: nestedBody)
                    let atRuleCSS = trimmedNested + " { " + reparented + " }"
                    let innerRules = parseRules(atRuleCSS, mediaQueries: mediaQueries, context: context)
                    rules.append(contentsOf: innerRules)
                    continue
                }

                // Resolve the nested selector relative to the parent
                let combined = resolveNestedSelector(parent: selectorString, nested: trimmedNested)
                let nestedRules = parseRules(combined + " { " + nestedBody + " }", mediaQueries: mediaQueries, context: context)
                rules.append(contentsOf: nestedRules)
            }
        }

        return rules
    }

    // MARK: - Selector validity (Selectors 4 §18.1)

    /// Selectors 4 §18.1: "if just one simple selector in a selector list is
    /// invalid, the whole selector list must be considered invalid" — so the
    /// rule is dropped entirely, not merely for that one group.
    ///
    /// The only judgement call is *which* unknown pseudo names count as invalid. Our selector parser records anything
    /// it does not implement as `.unsupported(name)`, but some of those are perfectly valid selectors that simply never
    /// match here (`:valid`, `::part()`), and dropping their rules would lose the *other* groups in the list. The split
    /// below was measured against iOS WKWebView with a probe page: every `-webkit-` prefixed name parses (which is why
    /// a reference site's `_::-webkit-full-page-media, …` hack works in Safari), as do the standard pseudos listed
    /// here, while `-moz-`/`-ms-`/`-khtml-`/ `-internal-` prefixed names and unknown bare names do not.
    static func selectorListIsValid(_ list: CSSSelectorList) -> Bool {
        guard list.isValid else { return false }
        return list.selectors.allSatisfy(complexSelectorIsValid)
    }

    private static func complexSelectorIsValid(_ complex: CSSComplexSelector) -> Bool {
        for part in complex.parts {
            for component in part.selector.components {
                if !componentIsValid(component) { return false }
            }
        }
        return true
    }

    private static func componentIsValid(_ component: CSSSelectorComponent) -> Bool {
        switch component {
        case .unsupported(let name):
            return unknownSelectorNameIsValid(name)
        case .pseudoMatchesAny, .pseudoWhere:
            // Selectors 4 §3.1: `:is()` and `:where()` take a *forgiving*
            // selector list — an invalid selector inside them is dropped and
            // the rest of the list still works.
            return true
        case .pseudoNot(let selectors):
            return selectors.allSatisfy(complexSelectorIsValid)
        case .pseudoHas(let has):
            return has.selectors.allSatisfy(complexSelectorIsValid)
        case .pseudoNthChild(_, _, let of), .pseudoNthLastChild(_, _, let of):
            guard let of else { return true }
            return of.allSatisfy(complexSelectorIsValid)
        default:
            return true
        }
    }

    /// `name` is `":foo"`, `":foo()"`, `"::foo"` (an unknown pseudo) or a
    /// namespace marker like `"svg|rect"` (undeclared prefix → invalid).
    private static func unknownSelectorNameIsValid(_ name: String) -> Bool {
        var n = name
        let isPseudoElement: Bool
        if n.hasPrefix("::") {
            n = String(n.dropFirst(2))
            isPseudoElement = true
        } else if n.hasPrefix(":") {
            n = String(n.dropFirst())
            isPseudoElement = false
        } else {
            return false
        }
        if n.hasSuffix("()") { n = String(n.dropLast(2)) }
        n = n.lowercased()
        if n.hasPrefix("-webkit-") { return true }
        if n.hasPrefix("-") { return false }
        return isPseudoElement ? knownPseudoElementNames.contains(n) : knownPseudoClassNames.contains(n)
    }

    /// Pseudo-classes WebKit parses that this engine does not evaluate. They
    /// keep their rule alive (and never match).
    private static let knownPseudoClassNames: Set<String> = [
        "valid", "invalid", "in-range", "out-of-range", "user-valid", "user-invalid",
        "autofill", "fullscreen", "modal", "popover-open", "host", "host-context",
        "state", "picture-in-picture", "playing", "paused", "seeking", "buffering",
        "stalled", "muted", "volume-locked", "current", "past", "future",
        "active-view-transition", "active-view-transition-type",
    ]

    /// Pseudo-elements WebKit parses that this engine does not render.
    private static let knownPseudoElementNames: Set<String> = [
        "part", "slotted", "cue", "cue-region", "grammar-error", "spelling-error",
        "target-text", "highlight", "view-transition", "view-transition-group",
        "view-transition-image-pair", "view-transition-old", "view-transition-new",
        "details-content", "first-line", "first-letter", "before", "after",
        "selection", "backdrop", "marker", "placeholder", "file-selector-button",
    ]

    // MARK: - CSS Nesting Helpers

    /// Separate a declaration block into plain declarations and nested rule blocks.
    /// Input: "color: red; & .child { max-height: 0; } font-size: 14px;"
    /// Returns: ("color: red; font-size: 14px;", [("& .child", "max-height: 0;")])
    private static func separateNestedBlocks(_ block: String) -> (String, [(selector: String, body: String)]) {
        let chars = Array(block)
        var plainParts = ""
        var nestedBlocks: [(String, String)] = []
        var i = 0

        while i < chars.count {
            // Skip /* ... */ comments
            if i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "*" {
                plainParts.append(chars[i])
                plainParts.append(chars[i + 1])
                i += 2
                while i + 1 < chars.count {
                    plainParts.append(chars[i])
                    if chars[i] == "*" && chars[i + 1] == "/" {
                        plainParts.append(chars[i + 1])
                        i += 2
                        break
                    }
                    i += 1
                }
                continue
            }

            // Detect opening brace — everything before it is a nested selector
            if chars[i] == "{" {
                // Walk back to find the start of the nested selector
                // (everything after the last ';' or start of block)
                let beforeBrace = plainParts
                // Find the last semicolon or start to split the selector from the plain decls
                var selectorStart = beforeBrace.count
                var parenD = 0
                for (j, ch) in beforeBrace.enumerated().reversed() {
                    if ch == ")" { parenD += 1 }
                    if ch == "(" { parenD = max(0, parenD - 1) }
                    if ch == ";" && parenD == 0 {
                        selectorStart = j + 1
                        break
                    }
                    if j == 0 { selectorStart = 0 }
                }
                let selector = String(beforeBrace.dropFirst(selectorStart)).trimmingCharacters(in: .whitespacesAndNewlines)
                plainParts = String(beforeBrace.prefix(selectorStart))

                // Extract the nested block body
                i += 1 // skip '{'
                var depth = 1
                var body = ""
                while i < chars.count && depth > 0 {
                    if chars[i] == "{" { depth += 1 }
                    if chars[i] == "}" { depth -= 1 }
                    if depth > 0 { body.append(chars[i]) }
                    i += 1
                }

                if !selector.isEmpty {
                    nestedBlocks.append((selector, body))
                }
                continue
            }

            plainParts.append(chars[i])
            i += 1
        }

        return (plainParts, nestedBlocks)
    }

    /// Resolve a nested selector relative to its parent.
    /// If the nested selector contains `&`, replace it with the parent selector.
    /// Otherwise, prepend the parent selector as a descendant combinator.
    private static func resolveNestedSelector(parent: String, nested: String) -> String {
        let trimmed = nested.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("&") {
            return trimmed.replacingOccurrences(of: "&", with: parent)
        }
        // No &: implicit descendant
        return parent + " " + trimmed
    }

    /// Prepend a parent selector to each rule selector in a CSS body string.
    /// Used for @media blocks nested inside a rule: `.parent { @media (...) { .child { ... } } }`
    /// becomes `.parent .child { ... }` inside the @media.
    private static func reparentNestedCSS(parentSelector: String, cssBody: String) -> String {
        // Simple approach: find each selector { ... } block and prepend parent
        let chars = Array(cssBody)
        var result = ""
        var i = 0
        while i < chars.count {
            // Find the next '{'
            let selectorStart = i
            while i < chars.count && chars[i] != "{" { i += 1 }
            guard i < chars.count else { break }
            let selector = String(chars[selectorStart..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !selector.isEmpty {
                let resolved = resolveNestedSelector(parent: parentSelector, nested: selector)
                result += resolved + " "
            }
            // Copy the { ... } block as-is
            var depth = 0
            while i < chars.count {
                result.append(chars[i])
                if chars[i] == "{" { depth += 1 }
                if chars[i] == "}" { depth -= 1; if depth == 0 { i += 1; break } }
                i += 1
            }
            result += " "
        }
        return result
    }

    /// Parse a declarations block like "color: red; font-size: 14px".
    static func parseDeclarations(_ block: String) -> [CSSDeclaration] {
        var declarations: [CSSDeclaration] = []
        // Handle nested parens/functions in values (e.g., rgb(1,2,3))
        let parts = splitDeclarations(block)

        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            guard let colonIndex = trimmed.firstIndex(of: ":") else { continue }
            let rawProperty = trimmed[trimmed.startIndex..<colonIndex]
                .trimmingCharacters(in: .whitespaces)
            // Variables 1 §2: custom property names are case-sensitive
            // (`--UP` does not answer `var(--up)`); every other property name
            // is ASCII case-insensitive.
            let property = rawProperty.hasPrefix("--") ? rawProperty : rawProperty.lowercased()
            var value = String(trimmed[trimmed.index(after: colonIndex)...])
                .trimmingCharacters(in: .whitespaces)

            let isImportant = stripImportant(&value)

            // Variables 1 §2.1: an empty custom property value (`--x:;`) is
            // valid — it substitutes as nothing, unlike the guaranteed-invalid
            // `initial`. An empty value on any other property is invalid.
            guard !property.isEmpty, !value.isEmpty || property.hasPrefix("--") else { continue }

            // Syntax 3 §5.4.4 / CSS 2.2 §4.2: a declaration whose value does not
            // match its property's grammar is *ignored* — dropped here, so the
            // declaration it would have overridden keeps winning.
            guard property.hasPrefix("--")
                || CSSValueParser.declarationIsValid(property: property, value: value) else { continue }

            declarations.append(CSSDeclaration(
                property: property,
                value: value,
                isImportant: isImportant
            ))
        }

        return declarations
    }

    /// Syntax 3 §5.4.4 "consume a declaration": when the last two non-whitespace
    /// tokens of the value are a `!` delim and an ident ASCII-case-insensitively
    /// equal to `important`, they are removed and the declaration is important.
    /// Whitespace may separate the two (`60px !  IMPORTANT`, `62px ! important`);
    /// the old `hasSuffix("!important")` test missed both, and its
    /// `replacingOccurrences` also deleted a `!important` anywhere else in the value.
    static func stripImportant(_ value: inout String) -> Bool {
        let keyword = "important"
        guard value.count > keyword.count,
              value.suffix(keyword.count).lowercased() == keyword else { return false }
        var head = value.dropLast(keyword.count)
        while let last = head.last, last == " " || last == "\t" || last == "\n" || last == "\r" {
            head = head.dropLast()
        }
        guard head.last == "!" else { return false }
        value = String(head.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        return true
    }

    /// Split declarations by semicolons, respecting parentheses and skipping comments.
    private static func splitDeclarations(_ block: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var parenDepth = 0
        let chars = Array(block)
        var i = 0

        while i < chars.count {
            // Skip /* ... */ comments
            if i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count {
                    if chars[i] == "*" && chars[i + 1] == "/" {
                        i += 2
                        break
                    }
                    i += 1
                }
                continue
            }
            let ch = chars[i]
            if ch == "(" { parenDepth += 1 }
            if ch == ")" { parenDepth = max(0, parenDepth - 1) }
            if ch == ";" && parenDepth == 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
            i += 1
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(current)
        }
        return parts
    }

    private static func skipWhitespace(_ chars: [Character], _ pos: inout Int) {
        while pos < chars.count && (chars[pos] == " " || chars[pos] == "\t" || chars[pos] == "\n" || chars[pos] == "\r") {
            pos += 1
        }
    }

    private static func skipAtRule(_ chars: [Character], _ pos: inout Int) {
        // Skip @-rules: @import, @charset, @media { ... }, @keyframes { ... }
        pos += 1 // skip '@'
        while pos < chars.count {
            if chars[pos] == ";" {
                pos += 1
                return
            }
            if chars[pos] == "{" {
                // Skip nested block
                var depth = 1
                pos += 1
                while pos < chars.count && depth > 0 {
                    if chars[pos] == "{" { depth += 1 }
                    if chars[pos] == "}" { depth -= 1 }
                    pos += 1
                }
                return
            }
            pos += 1
        }
    }

    private static func parseMediaAtRule(
        _ chars: [Character],
        _ pos: inout Int,
        activeMediaQueries: [CSSMediaQuery],
        outputRules: inout [CSSRule],
        context: CSSParseContext
    ) -> Bool {
        guard matchAheadCaseInsensitive(chars, pos: pos, pattern: "@media") else {
            return false
        }

        pos += 6 // Skip "@media"
        skipWhitespace(chars, &pos)
        let conditionStart = pos
        while pos < chars.count && chars[pos] != "{" {
            pos += 1
        }
        guard pos < chars.count, chars[pos] == "{" else {
            return false
        }

        let condition = String(chars[conditionStart..<pos]).trimmingCharacters(in: .whitespacesAndNewlines)
        pos += 1 // skip "{"

        let blockStart = pos
        var depth = 1
        while pos < chars.count && depth > 0 {
            if chars[pos] == "{" { depth += 1 }
            if chars[pos] == "}" { depth -= 1 }
            if depth > 0 { pos += 1 }
        }
        let block = String(chars[blockStart..<pos])
        if pos < chars.count { pos += 1 } // skip closing "}"

        let parsedQueries = parseMediaQueryList(condition)
        if parsedQueries.isEmpty {
            // An empty media query list is true (Media Queries 4 §2.1): `@media { … }` applies everywhere. Stitches (a
            // page) puts every style group in one; dropping them left the page unstyled.
            outputRules.append(contentsOf: parseRules(block, mediaQueries: activeMediaQueries, context: context))
            return true
        }

        for query in parsedQueries {
            let nestedRules = parseRules(block, mediaQueries: activeMediaQueries + [query], context: context)
            outputRules.append(contentsOf: nestedRules)
        }

        return true
    }

    // MARK: - @supports

    /// Parses `@supports <condition> { ... }`, applying the body only when the
    /// condition evaluates true against our supported property list.
    private static func parseSupportsAtRule(
        _ chars: [Character],
        _ pos: inout Int,
        activeMediaQueries: [CSSMediaQuery],
        outputRules: inout [CSSRule],
        context: CSSParseContext
    ) -> Bool {
        guard matchAheadCaseInsensitive(chars, pos: pos, pattern: "@supports") else { return false }
        pos += "@supports".count
        skipWhitespace(chars, &pos)
        let preludeStart = pos
        while pos < chars.count && chars[pos] != "{" && chars[pos] != ";" { pos += 1 }
        if pos >= chars.count || chars[pos] == ";" {
            if pos < chars.count { pos += 1 }
            return true
        }
        let prelude = String(chars[preludeStart..<pos]).trimmingCharacters(in: .whitespacesAndNewlines)
        pos += 1 // skip "{"
        let blockStart = pos
        var depth = 1
        while pos < chars.count && depth > 0 {
            if chars[pos] == "{" { depth += 1 }
            if chars[pos] == "}" { depth -= 1 }
            if depth > 0 { pos += 1 }
        }
        let block = String(chars[blockStart..<pos])
        if pos < chars.count { pos += 1 }

        let perfStart = PerfTrace.enabled ? CFAbsoluteTimeGetCurrent() : 0
        let supported = evaluateSupportsCondition(prelude)
        if PerfTrace.enabled { PerfTrace.count("css.parser.supports", ms: (CFAbsoluteTimeGetCurrent() - perfStart) * 1000) }
        if supported {
            outputRules.append(contentsOf: parseRules(block, mediaQueries: activeMediaQueries, context: context))
        }
        return true
    }

    /// Evaluates a `@supports` condition (Conditional 3 §2 / 4 §5 / 5 §6):
    ///
    ///     <supports-condition> = not <supports-in-parens>
    ///                          | <supports-in-parens> [ and <supports-in-parens> ]*
    ///                          | <supports-in-parens> [ or <supports-in-parens> ]*
    ///     <supports-in-parens> = ( <supports-condition> ) | ( <declaration> )
    ///                          | selector() | font-format() | font-tech() | <general-enclosed>
    ///
    /// A syntax error (mixed `and`/`or`, `not not`, `and not (…)` without parens,
    /// `and(`…) makes the whole condition false, like WebKit; `<general-enclosed>`
    /// (`(foo)`, `foo(bar)`) is false. Declarations are decided by
    /// `supportsDeclaration` (value grammars, perf fix "value grammars replace the
    /// @supports reflection probe").
    ///
    /// Perf fix: a condition's answer is a property of this engine, not of the page, so it is computed once per
    /// condition text per process (`SupportsMemo`) — a reference site's `main.css` repeats the same four `mask-image`
    /// conditions ~200 times, which cost 84 % of its parse.
    public static func evaluateSupportsCondition(_ condition: String) -> Bool {
        let text = condition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        return SupportsMemo.shared.condition(text) {
            var parser = SupportsConditionParser(text)
            return parser.parseWhole() ?? false
        }
    }

    /// `CSS.supports(conditionText)` (CSSOM §6.8.1 / Conditional 3 §7.1): the
    /// text as a `<supports-condition>`, else wrapped in parentheses
    /// (`CSS.supports("display: flex")` is true).
    public static func cssSupports(conditionText: String) -> Bool {
        let text = conditionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        var parser = SupportsConditionParser(text)
        if let v = parser.parseWhole() { return v }
        var wrapped = SupportsConditionParser("(" + text + ")")
        return wrapped.parseWhole() ?? false
    }

    /// `CSS.supports(property, value)`: the declaration alone (no `!important`).
    public static func cssSupports(property: String, value: String) -> Bool {
        let name = property.hasPrefix("--") ? property : property.lowercased()
        guard name == name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return false }
        return supportsDeclaration(property: name, value: value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Recursive-descent parser for `<supports-condition>`; `nil` = syntax error.
    private struct SupportsConditionParser {
        let c: [Character]
        var i = 0

        init(_ text: String) { c = Array(text) }

        mutating func parseWhole() -> Bool? {
            guard let v = condition() else { return nil }
            skipWS()
            return i == c.count ? v : nil
        }

        private mutating func skipWS() { while i < c.count, c[i].isWhitespace { i += 1 } }

        /// A keyword (`not`/`and`/`or`, case-insensitive) followed by whitespace.
        /// `and(` is a function token, not the keyword.
        private mutating func keyword(_ k: String) -> Bool {
            let n = k.count
            guard i + n < c.count, String(c[i..<(i + n)]).lowercased() == k, c[i + n].isWhitespace else { return false }
            i += n
            return true
        }

        mutating func condition() -> Bool? {
            skipWS()
            if keyword("not") {
                guard let v = inParens() else { return nil }
                return !v
            }
            guard var result = inParens() else { return nil }
            var op: String?
            while true {
                let save = i
                skipWS()
                if i >= c.count || c[i] == ")" { i = save; break }
                let this: String
                if keyword("and") { this = "and" } else if keyword("or") { this = "or" } else { return nil }
                if let op, op != this { return nil }          // `a and b or c`: invalid
                op = this
                guard let v = inParens() else { return nil }
                result = this == "and" ? (result && v) : (result || v)
            }
            return result
        }

        /// The index just past the `)` matching the `(` at `open` (strings and
        /// nesting respected); the end of the text when unclosed (EOF closes).
        private func matchingClose(_ open: Int) -> (inner: String, next: Int) {
            var depth = 0
            var k = open
            var quote: Character?
            while k < c.count {
                let ch = c[k]
                if let q = quote {
                    if ch == "\\" { k += 2; continue }
                    if ch == q { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == "(" || ch == "[" || ch == "{" {
                    depth += 1
                } else if ch == ")" || ch == "]" || ch == "}" {
                    depth -= 1
                    if depth == 0 { return (String(c[(open + 1)..<k]), k + 1) }
                }
                k += 1
            }
            return (String(c[min(open + 1, c.count)..<c.count]), c.count)
        }

        mutating func inParens() -> Bool? {
            skipWS()
            guard i < c.count else { return nil }
            if c[i] == "(" {
                let (inner, next) = matchingClose(i)
                i = next
                var nested = SupportsConditionParser(inner)
                if let v = nested.parseWhole() { return v }
                return CSSParser.evaluateSupportsDeclarationText(inner) ?? false   // else <general-enclosed>
            }
            // A function: selector() / font-format() / font-tech() / <general-enclosed>.
            var k = i
            while k < c.count, c[k].isLetter || c[k].isNumber || c[k] == "-" || c[k] == "_" { k += 1 }
            guard k > i, k < c.count, c[k] == "(" else { return nil }
            let name = String(c[i..<k]).lowercased()
            let (inner, next) = matchingClose(k)
            i = next
            return CSSParser.evaluateSupportsFunction(name, inner)
        }
    }

    /// `selector()` / `font-format()` / `font-tech()`; any other function is
    /// `<general-enclosed>` (false).
    private static func evaluateSupportsFunction(_ name: String, _ rawInner: String) -> Bool {
        let inner = rawInner.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "selector":
            // Conditional 4 §5: `selector()` is true when the UA can parse the
            // selector, whether or not it can currently match anything.
            guard !inner.isEmpty else { return false }
            let list = CSSSelectorParser.parse(inner)
            return !list.selectors.isEmpty && selectorListIsValid(list)
        case "font-format", "font-tech":
            // Conditional 5 §6.1 (`font-format()`) / §6.2 (`font-tech()`): one keyword
            // (a string is invalid there), true when the UA supports that font
            // format / technology. WebKit iOS (`FontCustomPlatformData::supportsFormat`
            // / `supportsTechnology`, CoreText) — probed with `CSS.supports` in WKWebView:
            // woff2 woff truetype opentype svg yes, collection embedded-opentype no;
            // variations color-colrv0 color-svg color-sbix features-opentype
            // features-aat palettes yes, color-colrv1 color-cbdt features-graphite
            // incremental no; a list (`font-tech(a, b)`) no.
            let supported = name == "font-format" ? supportedFontFormats : supportedFontTechnologies
            return supported.contains(inner.lowercased())
        default:
            return false
        }
    }

    /// `property: value` inside `( … )`; `nil` when the text is not a
    /// declaration (then it is `<general-enclosed>`). A trailing `!important`
    /// is part of a declaration and allowed here (not in `CSS.supports(p, v)`).
    private static func evaluateSupportsDeclarationText(_ text: String) -> Bool? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let rawProperty = text[text.startIndex..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawProperty.isEmpty,
              rawProperty.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || !$0.isASCII }) else { return nil }
        let property = rawProperty.hasPrefix("--") ? rawProperty : rawProperty.lowercased()
        var value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if let bang = value.lastIndex(of: "!"),
           value[value.index(after: bang)...].trimmingCharacters(in: .whitespaces).lowercased() == "important" {
            value = value[..<bang].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return supportsDeclaration(property: property, value: value)
    }

    /// Conditional Rules 3 §6: a `(property: value)` condition is true only when
    /// the UA *parses the whole declaration successfully*. Checking the property
    /// name alone made `@supports (display: bogus)` true.
    ///
    /// Perf fix "value grammars replace the @supports reflection probe": every
    /// property is decided by a grammar — `CSSValueParser.declarationIsValid`
    /// for `validatedProperties`, `CSSPropertyGrammar` (Style/) for the rest
    /// (WebKit's accept/reject level, incl. the properties WebKit does not know).
    /// The old reflection probe (apply the value, a garbage value and nothing to
    /// three `ResolvedStyle`s and compare) only runs for a property our value
    /// parser lists but no grammar covers — none today; `HYDRADOM_SUPPORTS_DEBUG=1`
    /// logs each such probe (and every declaration's answer).
    static func supportsDeclaration(property: String, value: String) -> Bool {
        SupportsMemo.shared.declaration(property: property, value: value) {
            let answer = supportsDeclarationUncached(property: property, value: value)
            if supportsDebug { print("[Supports] (\(property): \(value)) -> \(answer)") }
            return answer
        }
    }

    private static let supportsDebug = ProcessInfo.processInfo.environment["HYDRADOM_SUPPORTS_DEBUG"] == "1"
    /// A/B: `HYDRADOM_SUPPORTS_GRAMMAR=0` skips `CSSPropertyGrammar` (every non-validated
    /// property goes through the reflection probe again, as before this fix).
    private static let supportsGrammarEnabled = ProcessInfo.processInfo.environment["HYDRADOM_SUPPORTS_GRAMMAR"] != "0"

    private static func supportsDeclarationUncached(property: String, value: String) -> Bool {
        // The value must be a well-formed component-value list: no top-level
        // `;`/`!`, no unmatched `)`/`]`/`}`, no bad string/url.
        var tokenizer = CSSComponentTokenizer(value)
        guard tokenizer.parseList() != nil else { return false }
        // Custom properties accept any token stream, even an empty one
        // (Variables 1 §2; `@property` syntax is checked at computed-value time).
        if property.hasPrefix("--") { return true }
        let lowerValue = value.lowercased()
        guard !lowerValue.isEmpty else { return false }
        // Known to WebKit? A grammar entry that says "unsupported" wins over our
        // lenient value parser (`-moz-*`, unprefixed `user-select`, …).
        let hasGrammar = supportsGrammarEnabled && CSSPropertyGrammar.hasEntry(property)
        guard hasGrammar || CSSValueParser.supports(property: property) else { return false }
        if hasGrammar, CSSPropertyGrammar.isUnsupported(property) { return false }
        // CSS-wide keywords are valid on every property (Cascade 4 §7).
        if ["inherit", "initial", "unset", "revert", "revert-layer"].contains(lowerValue) { return true }
        // A `var()`/`env()`/`attr()` substitution is valid at parse time whatever it resolves to.
        if lowerValue.contains("var(") || lowerValue.contains("env(") || lowerValue.contains("attr(") { return true }
        // A property with a real grammar answers from it directly.
        if CSSValueParser.validatedProperties.contains(CSSValueParser.logicalToPhysical[property] ?? property) {
            return CSSValueParser.declarationIsValid(property: property, value: value)
        }
        if hasGrammar, let answer = CSSPropertyGrammar.matches(property: property, value: value) { return answer }
        if supportsDebug { print("[Supports] reflection probe for (\(property): \(value)) — \(property) has no value grammar (add one to Style/CSSPropertyGrammarTables.swift)") }
        return reflectionProbe(property: property, value: value)
    }

    private static func reflectionProbe(property: String, value: String) -> Bool {
        let probeParser = CSSValueParser()
        /// Serialised style after applying `property: raw`; `nil` applies
        /// nothing and yields the untouched initial style.
        func probe(_ raw: String?) -> String {
            var style = ResolvedStyle()
            if let raw {
                probeParser.apply(
                    declaration: CSSDeclaration(property: property, value: raw, isImportant: false),
                    to: &style,
                    phaseFilter: nil
                )
            }
            // `PseudoElementStyle` is a class; its description carries an
            // address, which would make every probe look different.
            style.beforePseudo = nil
            style.afterPseudo = nil
            return probeFingerprint(style)
        }
        let real = probe(value)
        let garbage = SupportsMemo.shared.garbageProbe(property: property) {
            probe("rn\u{2060}unsupported\u{2060}value")
        }
        if real != garbage { return true }
        // Indistinguishable from garbage: the parser either read the value and
        // rejected it (the garbage probe moved the style), or has no case for
        // the property at all (then the property-level answer stands).
        return garbage == SupportsMemo.shared.initialProbe { probe(nil) }
    }

    /// `String(describing: style)` field by field, with the (mostly) `nil`
    /// fields short-circuited: equal exactly when the full descriptions are,
    /// but a fresh style is almost all `nil` and describing those through
    /// `print`'s reflection was ~8 ms per probe (perf fix: @supports memo).
    private static func probeFingerprint(_ style: ResolvedStyle) -> String {
        var out = ""
        for child in Mirror(reflecting: style).children {
            out += child.label ?? "_"
            out += "="
            let value = Mirror(reflecting: child.value)
            if value.displayStyle == .optional, value.children.isEmpty {
                out += "nil"
            } else {
                out += String(describing: child.value)
            }
            out += ";"
        }
        return out
    }

    /// `font-format()` keywords WebKit on Apple platforms supports.
    private static let supportedFontFormats: Set<String> = ["woff2", "woff", "truetype", "opentype", "svg"]

    /// `font-tech()` keywords WebKit on Apple platforms supports.
    private static let supportedFontTechnologies: Set<String> = [
        "variations", "color-colrv0", "color-svg", "color-sbix", "features-opentype", "features-aat", "palettes",
    ]

    // MARK: - @property

    /// `@property --name { syntax: …; inherits: …; initial-value: … }`
    /// (Properties & Values API 1 §3), registered with `CSSPropertyRegistry`.
    private static func parsePropertyAtRule(_ chars: [Character], _ pos: inout Int, context: CSSParseContext) -> Bool {
        guard matchAheadCaseInsensitive(chars, pos: pos, pattern: "@property") else { return false }
        var p = pos + "@property".count
        guard p < chars.count, chars[p].isWhitespace else { return false }
        let preludeStart = p
        while p < chars.count, chars[p] != "{", chars[p] != ";" { p += 1 }
        guard p < chars.count, chars[p] == "{" else { return false }
        let prelude = String(chars[preludeStart..<p])
        p += 1
        let bodyStart = p
        var depth = 1
        while p < chars.count {
            if chars[p] == "{" { depth += 1 }
            if chars[p] == "}" { depth -= 1; if depth == 0 { break } }
            p += 1
        }
        let body = String(chars[bodyStart..<min(p, chars.count)])
        pos = min(p + 1, chars.count)
        if let registration = CSSPropertyRegistry.parseAtRule(prelude: prelude, body: body) {
            context.propertyRegistrations.append(registration)   // registered by `parse`
        }
        return true
    }

    // MARK: - @font-face

    private static func parseFontFaceAtRule(_ chars: [Character], _ pos: inout Int, context: CSSParseContext) -> Bool {
        guard matchAheadCaseInsensitive(chars, pos: pos, pattern: "@font-face") else { return false }
        pos += "@font-face".count
        while pos < chars.count && chars[pos] != "{" && chars[pos] != ";" { pos += 1 }
        if pos >= chars.count || chars[pos] == ";" {
            if pos < chars.count { pos += 1 }
            return true
        }
        pos += 1
        let blockStart = pos
        var depth = 1
        while pos < chars.count && depth > 0 {
            if chars[pos] == "{" { depth += 1 }
            if chars[pos] == "}" { depth -= 1 }
            if depth > 0 { pos += 1 }
        }
        let block = String(chars[blockStart..<pos])
        if pos < chars.count { pos += 1 }

        if let face = parseFontFaceBlock(block) {
            context.fontFaces.append(face)
        }
        return true
    }

    /// Builds a `CSSFontFace` from the declarations inside `@font-face { ... }`.
    static func parseFontFaceBlock(_ block: String) -> CSSFontFace? {
        let decls = parseDeclarations(block)
        var family: String?
        var sources: [CSSFontFaceSource] = []
        var localNames: [String] = []
        var weightRange: ClosedRange<Int> = 400...400
        var style = "normal"
        var display: String?

        for decl in decls {
            switch decl.property {
            case "font-family":
                family = stripQuotes(decl.value)
            case "src":
                for entry in splitTopLevelCommas(decl.value) {
                    let e = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let local = functionArgument(in: e, name: "local") {
                        localNames.append(stripQuotes(local))
                    } else if let url = functionArgument(in: e, name: "url") {
                        let format = functionArgument(in: e, name: "format").map { stripQuotes($0).lowercased() }
                        sources.append(CSSFontFaceSource(url: stripQuotes(url), format: format))
                    }
                }
            case "font-weight":
                weightRange = parseFontWeightRange(decl.value)
            case "font-style":
                let v = decl.value.lowercased()
                style = (v.hasPrefix("italic") || v.hasPrefix("oblique")) ? "italic" : "normal"
            case "font-display":
                display = decl.value.lowercased()
            default:
                break
            }
        }

        guard let family, !family.isEmpty, !(sources.isEmpty && localNames.isEmpty) else { return nil }
        return CSSFontFace(family: family, sources: sources, localNames: localNames,
                           weightRange: weightRange, style: style, display: display)
    }

    private static func parseFontWeightRange(_ value: String) -> ClosedRange<Int> {
        func weight(_ token: String) -> Int? {
            switch token.lowercased() {
            case "normal": return 400
            case "bold": return 700
            default: return Int(token).map { max(1, min(1000, $0)) }
            }
        }
        let parts = value.split(whereSeparator: \.isWhitespace).map(String.init)
        let weights = parts.compactMap(weight)
        if weights.count >= 2 { return min(weights[0], weights[1])...max(weights[0], weights[1]) }
        if let w = weights.first { return w...w }
        return 400...400
    }

    /// Returns the raw argument of `name(...)` inside `text`, or nil when absent.
    private static func functionArgument(in text: String, name: String) -> String? {
        guard let open = text.range(of: name + "(", options: .caseInsensitive) else { return nil }
        // Make sure the match is at a token boundary (e.g. don't match "url(" inside "xurl(").
        if open.lowerBound > text.startIndex {
            let before = text[text.index(before: open.lowerBound)]
            if before.isLetter || before == "-" { return nil }
        }
        var depth = 1
        var idx = open.upperBound
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "(" { depth += 1 }
            if ch == ")" {
                depth -= 1
                if depth == 0 {
                    return String(text[open.upperBound..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func stripQuotes(_ value: String) -> String {
        var v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")), v.count >= 2 {
            v = String(v.dropFirst().dropLast())
        }
        return v
    }

    private static func splitTopLevelCommas(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var inQuote: Character? = nil
        for ch in value {
            if let q = inQuote {
                current.append(ch)
                if ch == q { inQuote = nil }
                continue
            }
            if ch == "\"" || ch == "'" { inQuote = ch; current.append(ch); continue }
            if ch == "(" { depth += 1 }
            if ch == ")" { depth = max(0, depth - 1) }
            if ch == "," && depth == 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(current) }
        return parts
    }

    // MARK: - @keyframes

    private static func parseKeyframesAtRule(_ chars: [Character], _ pos: inout Int, context: CSSParseContext) -> Bool {
        let patterns = ["@keyframes", "@-webkit-keyframes", "@-moz-keyframes", "@-o-keyframes"]
        guard let pattern = patterns.first(where: { matchAheadCaseInsensitive(chars, pos: pos, pattern: $0) }) else {
            return false
        }
        pos += pattern.count
        skipWhitespace(chars, &pos)
        let nameStart = pos
        while pos < chars.count && chars[pos] != "{" && chars[pos] != ";" { pos += 1 }
        if pos >= chars.count || chars[pos] == ";" {
            if pos < chars.count { pos += 1 }
            return true
        }
        let name = stripQuotes(String(chars[nameStart..<pos]))
        pos += 1
        let blockStart = pos
        var depth = 1
        while pos < chars.count && depth > 0 {
            if chars[pos] == "{" { depth += 1 }
            if chars[pos] == "}" { depth -= 1 }
            if depth > 0 { pos += 1 }
        }
        let block = String(chars[blockStart..<pos])
        if pos < chars.count { pos += 1 }

        guard !name.isEmpty else { return true }
        let frames = parseKeyframeBlocks(block)
        if !frames.isEmpty {
            context.keyframes.append(CSSKeyframes(name: name, frames: frames))
        }
        return true
    }

    /// Parses the inside of a `@keyframes` block into offset → declarations pairs.
    static func parseKeyframeBlocks(_ block: String) -> [CSSKeyframe] {
        let chars = Array(block)
        var pos = 0
        var frames: [CSSKeyframe] = []
        while pos < chars.count {
            skipWhitespace(chars, &pos)
            guard pos < chars.count else { break }
            if pos + 1 < chars.count && chars[pos] == "/" && chars[pos + 1] == "*" {
                pos += 2
                while pos + 1 < chars.count && !(chars[pos] == "*" && chars[pos + 1] == "/") { pos += 1 }
                pos = min(chars.count, pos + 2)
                continue
            }
            let selStart = pos
            while pos < chars.count && chars[pos] != "{" { pos += 1 }
            guard pos < chars.count else { break }
            let selectorText = String(chars[selStart..<pos]).trimmingCharacters(in: .whitespacesAndNewlines)
            pos += 1
            let bodyStart = pos
            var depth = 1
            while pos < chars.count && depth > 0 {
                if chars[pos] == "{" { depth += 1 }
                if chars[pos] == "}" { depth -= 1 }
                if depth > 0 { pos += 1 }
            }
            let body = String(chars[bodyStart..<pos])
            if pos < chars.count { pos += 1 }

            let declarations = parseDeclarations(body)
            for sel in selectorText.split(separator: ",") {
                let s = sel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let offset: Double?
                if s == "from" { offset = 0 }
                else if s == "to" { offset = 1 }
                else if s.hasSuffix("%"), let n = Double(s.dropLast()) { offset = max(0, min(1, n / 100)) }
                else { offset = nil }
                if let offset {
                    frames.append(CSSKeyframe(offset: offset, declarations: declarations))
                }
            }
        }
        return frames
    }

    private static func parseNestedAtRule(
        _ chars: [Character],
        _ pos: inout Int,
        ruleName: String,
        activeMediaQueries: [CSSMediaQuery],
        outputRules: inout [CSSRule],
        context: CSSParseContext
    ) -> Bool {
        let pattern = "@\(ruleName)"
        guard matchAheadCaseInsensitive(chars, pos: pos, pattern: pattern) else {
            return false
        }

        pos += pattern.count
        skipWhitespace(chars, &pos)

        // Skip at-rule prelude until block start.
        let preludeStart = pos
        while pos < chars.count && chars[pos] != "{" && chars[pos] != ";" {
            pos += 1
        }
        var activeMediaQueries = activeMediaQueries
        if ruleName == "container", pos <= chars.count,
           let query = containerQueryAsViewportQuery(String(chars[preludeStart..<min(pos, chars.count)])) {
            activeMediaQueries.append(query)
        } else {
            logUnconditionalAtRuleOnce(ruleName)
        }

        if pos >= chars.count || chars[pos] == ";" {
            if pos < chars.count { pos += 1 }
            return true
        }

        pos += 1 // skip "{"
        let blockStart = pos
        var depth = 1
        while pos < chars.count && depth > 0 {
            if chars[pos] == "{" { depth += 1 }
            if chars[pos] == "}" { depth -= 1 }
            if depth > 0 { pos += 1 }
        }

        let block = String(chars[blockStart..<pos])
        if pos < chars.count { pos += 1 } // skip closing "}"

        outputRules.append(contentsOf: parseRules(block, mediaQueries: activeMediaQueries, context: context))
        return true
    }

    /// Parses a CSS media query list string into an array of `CSSMediaQuery` values. This is used both for `@media`
    /// rules in stylesheets and for `media` attributes on HTML elements like `<source>`. An empty list is `[]`
    /// (matches); a malformed query is kept as one that never matches (MQ4 §3.2 `not all`), so it cannot make its list
    /// match everything by disappearing from it. `@container [<name>] <size-condition>` evaluated against the
    /// **viewport**. Container queries were applied unconditionally (no container sizes at cascade time), so every
    /// `@container (min-width: 961px)` desktop rule applied on a phone: a page showed its desktop nav and headline
    /// sizes. A query container is never wider than the viewport, so a `min-width` / `width >` test that fails on the
    /// viewport fails on the container too, and a `max-width` one that passes on the viewport passes on the container:
    /// the viewport answer is exact for the common mobile-first sheets and wrong only where a narrow container sits in
    /// a wide viewport (the old answer was wrong for every false query). nil (unconditional, as before) for `style()` /
    /// `scroll-state()` queries or a prelude that does not parse. `HYDRADOM_CONTAINER_QUERY_VIEWPORT_LEGACY=1` =
    /// unconditional; `HYDRADOM_CONTAINER_QUERY_DEBUG=1` logs each mapping.
    static func containerQueryAsViewportQuery(_ prelude: String) -> CSSMediaQuery? {
        if ProcessInfo.processInfo.environment["HYDRADOM_CONTAINER_QUERY_VIEWPORT_LEGACY"] == "1" { return nil }
        var text = prelude.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        guard !text.isEmpty, !lower.contains("style("), !lower.contains("scroll-state("), !lower.contains(",") else { return nil }
        // Leading container name: an identifier that is not a condition keyword.
        var name: String?
        if let first = text.first, first != "(" {
            let word = text.prefix { !$0.isWhitespace && $0 != "(" }
            if !["not", "and", "or"].contains(word.lowercased()) {
                name = String(word)
                text = String(text.dropFirst(word.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        guard !text.isEmpty else { return nil }
        // Logical size features are the physical ones for horizontal writing.
        text = text.replacingOccurrences(of: "inline-size", with: "width", options: .caseInsensitive)
            .replacingOccurrences(of: "block-size", with: "height", options: .caseInsensitive)
        var query = parseSingleMediaQuery(text)
        // the viewport answer is only the fallback; the cascade evaluates the condition against the element's query
        // container (`Style/CSSContainerQueries.swift`). `HYDRADOM_CONTAINER_QUERY_SIZE_LEGACY=1` = viewport only.
        if query != nil, !CSSContainerCondition.legacy {
            let axes = CSSContainerCondition.axes(of: text)
            query?.container = CSSContainerCondition(name: name, readsWidth: axes.width, readsHeight: axes.height)
        }
        if CSSContainerCondition.debug {
            print("[CSSContainerQuery] \(prelude) -> \(query == nil ? "unconditional" : "container \(name ?? "*") query \(text)")")
        }
        return query
    }

    public static func parseMediaQueryList(_ condition: String) -> [CSSMediaQuery] {
        CSSMediaQueryGrammar.splitList(condition).map { parseSingleMediaQuery($0) ?? .neverMatches }
    }

    /// One `<media-query>` (Media Queries 4 §3, `CSS/CSSMediaQueries.swift`): `[not|only]? <media-type> [and
    /// <condition>]?` or a bare `<media-condition>` with `and`/`or`/`not`, plain, boolean and range features (`(width
    /// >= 728px)`, `(400px < width <= 700px)`). nil when it does not parse. (The old regex scan read only
    /// min/max-width/height and a few keywords and let everything else match: a news site's `(width>=728px)` desktop
    /// rules applied on a phone.)
    public static func parseSingleMediaQuery(_ query: String) -> CSSMediaQuery? {
        guard let parsed = CSSMediaQueryGrammar.parseQuery(query) else { return nil }
        return CSSMediaQuery(mediaType: parsed.type, negated: parsed.negated, condition: parsed.condition)
    }

    static func parseMediaLength(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Font-relative units in a media query resolve against the *initial*
        // font-size (16 px), never the document's (Media Queries 4 §1.3), so the
        // 16 px base here is correct and not an approximation.
        if trimmed.hasSuffix("rem") {
            return (Double(trimmed.dropLast(3)) ?? 0) * 16
        }
        if trimmed.hasSuffix("em") {
            return (Double(trimmed.dropLast(2)) ?? 0) * 16
        }
        if trimmed.hasSuffix("ex") {
            return (Double(trimmed.dropLast(2)) ?? 0) * 8
        }
        if trimmed.hasSuffix("ch") {
            return (Double(trimmed.dropLast(2)) ?? 0) * 8
        }
        // px/pt/pc/in/cm/mm/Q
        if let absolute = CSSValueParser.resolveAbsoluteLength(trimmed) {
            return Double(absolute)
        }
        return Double(trimmed)
    }

    private static func matchAheadCaseInsensitive(_ chars: [Character], pos: Int, pattern: String) -> Bool {
        let patternChars = Array(pattern.lowercased())
        guard pos + patternChars.count <= chars.count else { return false }
        for (i, c) in patternChars.enumerated() {
            if String(chars[pos + i]).lowercased() != String(c) {
                return false
            }
        }
        return true
    }
}
