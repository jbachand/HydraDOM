import Foundation
import CoreGraphics

// (layering move, Style must not depend on Layout.)

// MARK: - CSS-wide keywords on the grid properties

nonisolated extension StyleResolver {
    /// `inherit` / `initial` / `unset` / `revert` on a grid or grid-alignment
    /// property: copy its stored forms (the boxed `gridExtras` value and the
    /// legacy flat fields) from `source` (Cascade 4 §7.3). Returns false for
    /// any other property.
    static func copyGridProperty(_ property: String, from source: ResolvedStyle,
                                 to target: inout ResolvedStyle) -> Bool {
        let sf = source.gridFields
        func extras(_ change: (inout CSSGridExtras.Fields) -> Void) { target.updateGridExtras(change) }
        switch property {
        case "grid-template-columns":
            target.gridTemplateColumns = source.gridTemplateColumns
            target.gridColumnsAutoRepeat = source.gridColumnsAutoRepeat
            target.gridColumnsAutoRepeatTracks = source.gridColumnsAutoRepeatTracks
            extras { $0.columns = sf.columns }
        case "grid-template-rows":
            target.gridTemplateRows = source.gridTemplateRows
            extras { $0.rows = sf.rows }
        case "grid-template-areas":
            target.gridTemplateAreas = source.gridTemplateAreas
        case "grid-template", "grid":
            target.gridTemplateColumns = source.gridTemplateColumns
            target.gridColumnsAutoRepeat = source.gridColumnsAutoRepeat
            target.gridColumnsAutoRepeatTracks = source.gridColumnsAutoRepeatTracks
            target.gridTemplateRows = source.gridTemplateRows
            target.gridTemplateAreas = source.gridTemplateAreas
            extras { $0.columns = sf.columns; $0.rows = sf.rows }
            if property == "grid" {
                target.gridAutoRows = source.gridAutoRows
                target.gridAutoColumns = source.gridAutoColumns
                target.gridAutoFlow = source.gridAutoFlow
                extras { $0.autoRows = sf.autoRows; $0.autoColumns = sf.autoColumns }
            }
        case "grid-auto-rows":
            target.gridAutoRows = source.gridAutoRows
            extras { $0.autoRows = sf.autoRows }
        case "grid-auto-columns":
            target.gridAutoColumns = source.gridAutoColumns
            extras { $0.autoColumns = sf.autoColumns }
        case "grid-auto-flow":
            target.gridAutoFlow = source.gridAutoFlow
        case "grid-row-start": extras { $0.rowStart = sf.rowStart }; target.gridRow = source.gridRow
        case "grid-row-end": extras { $0.rowEnd = sf.rowEnd }; target.gridRow = source.gridRow
        case "grid-column-start": extras { $0.columnStart = sf.columnStart }; target.gridColumn = source.gridColumn
        case "grid-column-end": extras { $0.columnEnd = sf.columnEnd }; target.gridColumn = source.gridColumn
        case "grid-row":
            target.gridRow = source.gridRow
            extras { $0.rowStart = sf.rowStart; $0.rowEnd = sf.rowEnd }
        case "grid-column":
            target.gridColumn = source.gridColumn
            extras { $0.columnStart = sf.columnStart; $0.columnEnd = sf.columnEnd }
        case "grid-area":
            target.gridRow = source.gridRow
            target.gridColumn = source.gridColumn
            target.gridAreaName = source.gridAreaName
            extras {
                $0.rowStart = sf.rowStart; $0.rowEnd = sf.rowEnd
                $0.columnStart = sf.columnStart; $0.columnEnd = sf.columnEnd
            }
        case "grid-gap":
            target.gap = source.gap
            target.rowGap = source.rowGap; target.rowGapPercent = source.rowGapPercent
            target.columnGap = source.columnGap; target.columnGapPercent = source.columnGapPercent
        case "grid-row-gap": target.rowGap = source.rowGap; target.rowGapPercent = source.rowGapPercent
        case "grid-column-gap": target.columnGap = source.columnGap; target.columnGapPercent = source.columnGapPercent
        case "justify-items":
            target.justifyItems = source.justifyItems
            target.alignSafety.remove(.justifyItems)
            target.alignSafety.formUnion(source.alignSafety.intersection(.justifyItems))
        case "justify-self":
            target.justifySelf = source.justifySelf
            target.alignSafety.remove(.justifySelf)
            target.alignSafety.formUnion(source.alignSafety.intersection(.justifySelf))
        case "place-items":
            target.alignItems = source.alignItems
            target.justifyItems = source.justifyItems
            target.alignSafety.subtract([.alignItems, .justifyItems])
            target.alignSafety.formUnion(source.alignSafety.intersection([.alignItems, .justifyItems]))
        case "place-self":
            target.alignSelf = source.alignSelf
            target.justifySelf = source.justifySelf
            target.alignSafety.subtract([.alignSelf, .justifySelf])
            target.alignSafety.formUnion(source.alignSafety.intersection([.alignSelf, .justifySelf]))
        case "place-content":
            target.alignContent = source.alignContent
            target.justifyContent = source.justifyContent
        default:
            return false
        }
        return true
    }
}
