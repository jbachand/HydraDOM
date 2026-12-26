import Foundation

// (layering move, ResolvedStyle.alignSafety and CSSValueParser.noteAlignSafety use it, and Style must not depend on
// Layout — Scripts/run_boot_harness.sh compiles Style without it.)

/// Box Alignment 3 §5.4 overflow position: which self-alignment properties
/// were declared `safe` (the default, `unsafe`, overflows both sides).
nonisolated public struct CSSAlignSafety: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let justifySelf = CSSAlignSafety(rawValue: 1)
    public static let justifyItems = CSSAlignSafety(rawValue: 2)
    public static let alignSelf = CSSAlignSafety(rawValue: 4)
    public static let alignItems = CSSAlignSafety(rawValue: 8)
}
