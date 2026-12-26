import Foundation

/// Parses inline `style="..."` attribute values into declarations.
nonisolated public struct InlineStyleParser: Sendable {

    public static func parse(_ styleValue: String) -> [CSSDeclaration] {
        // Reuse the regular declaration parser so inline styles support
        // complex CSS values the same way stylesheet rules do.
        CSSParser.parseDeclarations(styleValue)
    }
}
