import Foundation
import CoreGraphics

// (layering move, which now forwards here, CSSValueParser validates `background-blend-mode` with it, and Style must not
// depend on Renderer — Scripts/run_boot_harness.sh compiles Style without it.)

/// Compositing 1 §7 `<blend-mode>` keywords.
nonisolated enum CSSBlendMode {
    /// CA / CoreGraphics blend mode of a `background-blend-mode` keyword (nil for
    /// `normal` and anything invalid; `plus-lighter`/`plus-darker` are not
    /// background modes).
    static func backgroundBlendMode(_ css: String) -> CGBlendMode? {
        switch css {
        case "multiply": return .multiply
        case "screen": return .screen
        case "overlay": return .overlay
        case "darken": return .darken
        case "lighten": return .lighten
        case "color-dodge": return .colorDodge
        case "color-burn": return .colorBurn
        case "hard-light": return .hardLight
        case "soft-light": return .softLight
        case "difference": return .difference
        case "exclusion": return .exclusion
        case "hue": return .hue
        case "saturation": return .saturation
        case "color": return .color
        case "luminosity": return .luminosity
        default: return nil
        }
    }
}
