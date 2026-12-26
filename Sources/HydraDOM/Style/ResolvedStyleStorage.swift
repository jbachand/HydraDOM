import Foundation
import CoreGraphics
import SwiftUI

// MARK: - ResolvedStyle storage
//
// `ResolvedStyle` was a 2 792-byte struct (224 stored properties). Every style map (`[UUID: ResolvedStyle]`) paid that
// per *bucket* — a dictionary keeps its load factor under 3/4, so a reference site's 6 421 elements sat in 16 384
// buckets: 46 MB per map, ~7.2 KB per element —, and every copy (the layout's and the display-list builder's
// `BoxedStyle`s, the cascade's parent stack, `let s = map[id]!`) copied all of it and retained every reference.
//
// Now the stored properties live in one `ResolvedStyleFields` block behind a copy-on-write
// reference (`ResolvedStyleStorage`): a `ResolvedStyle` is 8 bytes, a copy is a retain, the
// first write to a shared block copies it (`ResolvedStyle._w()`). The properties keep their
// names and types (each is a forwarding accessor in `ResolvedStyle.swift`); `border`,
// `color` and `direction` keep their old `didSet` behaviour in their setters.
//
// Equal styles share one block: the cascade interns every element's final style
// (`ResolvedStyleInterner`, content equality `ResolvedStyleFields.sameContent`), so siblings
// with the same rules, consecutive style generations of an unchanged element and the
// layout's / builder's boxes all point at the same block. `HYDRADOM_STYLE_INTERN=0` = no interning
// (A/B). The block is read through a pointer (`let p`), not a class `var`, so reads and
// writes pay no dynamic exclusivity check.

/// Every stored property of `ResolvedStyle` but `customProperties` (generated from its declarations
/// — add a new stored property here *and* as a forwarding accessor in `ResolvedStyle.swift`).
nonisolated public struct ResolvedStyleFields {
    var display: CSSDisplay = .block
    var computedDisplay: String? = nil
    var depthCappedDisplay: String? = nil
    var flexDirection: CSSFlexDirection = .row
    var flexWrap: CSSFlexWrap = .nowrap
    var justifyContent: CSSJustifyContent = .flexStart
    var alignItems: CSSAlignItems = .stretch
    var flexGrow: CGFloat = 0
    var flexShrink: CGFloat = 1
    var flexBasis: CSSFlexBasis = .auto
    var alignSelf: CSSAlignSelf = .auto
    var alignContent: CSSAlignContent = .stretch
    var order: Int = 0
    var gap: CGFloat = 0
    var rowGap: CGFloat?
    var columnGap: CGFloat?
    var rowGapPercent: CGFloat?
    var columnGapPercent: CGFloat?
    var width: CGFloat?
    var height: CGFloat?
    var minWidth: CGFloat?
    var maxWidth: CGFloat?
    var minHeight: CGFloat?
    var maxHeight: CGFloat?
    var widthPercent: CGFloat?
    var heightPercent: CGFloat?
    var minWidthPercent: CGFloat?
    var maxWidthPercent: CGFloat?
    var minHeightPercent: CGFloat?
    var maxHeightPercent: CGFloat?
    var widthSizing: CSSIntrinsicSize?
    var minWidthSizing: CSSIntrinsicSize?
    var maxWidthSizing: CSSIntrinsicSize?
    var heightSizing: CSSIntrinsicSize?
    var widthCalcExpr: String?
    var heightCalcExpr: String?
    var minWidthCalcExpr: String?
    var maxWidthCalcExpr: String?
    var minHeightCalcExpr: String?
    var maxHeightCalcExpr: String?
    var aspectRatio: CGFloat?
    var aspectRatioAuto: Bool = false
    var imageRenderingValue: CSSImageRendering?
    var padding: CSSEdgeInsets = CSSEdgeInsets()
    var margin: CSSEdgeInsets = CSSEdgeInsets()
    var uaQuirkyMargins: UInt8 = 0
    var paddingPercent: CSSEdgePercents = CSSEdgePercents()
    var marginPercent: CSSEdgePercents = CSSEdgePercents()
    var marginAutoLeft: Bool = false
    var marginAutoRight: Bool = false
    var marginAutoTop: Bool = false
    var marginAutoBottom: Bool = false
    var border: CSSBorder = CSSBorder()
    var borderRadius: CSSBorderRadius = CSSBorderRadius()
    var color: Color?
    var storedBackgroundColor: Color?
    var backgroundColorIsCurrentColor: Bool = false
    var colorSchemeSupportsLight: Bool = false
    var colorSchemeSupportsDark: Bool = false
    var backgroundImageLayers: [CSSBackgroundImageLayer] = []
    var backgroundSizes: [CSSBackgroundSize] = []
    var backgroundRepeats: [CSSBackgroundRepeat] = []
    var backgroundPositions: [CSSBackgroundPosition] = []
    var backgroundOrigins: [CSSBackgroundBox] = []
    var backgroundClips: [CSSBackgroundBox] = []
    var backgroundAttachments: [CSSBackgroundAttachment] = []
    var backgroundBlendModes: [String] = []
    var fontSize: CGFloat?
    var fontWeight: Font.Weight?
    var fontFamily: String?
    var fontStyle: String?
    var fontWeightNumber: Int16?
    var fontStretch: CGFloat?
    var fontSynthesis: UInt8?
    var fontSizeKeyword: Int8 = 0
    var textAlign: CSSTextAlign?
    var textDecoration: CSSTextDecoration = CSSTextDecoration()
    var textShadows: [CSSTextShadow]? = nil
    var textUnderlineOffset: CSSTextDecorationLength? = nil
    var textUnderlinePosition: CSSTextUnderlinePosition? = nil
    var textDecorationSkipInk: Bool? = nil
    var webkitTextFillColor: CSSTextPaintColor? = nil
    var webkitTextStrokeColor: CSSTextPaintColor? = nil
    var webkitTextStrokeWidth: CGFloat? = nil
    var lineHeight: CGFloat?
    var lineHeightMultiplier: CGFloat?
    var lineHeightIsNormal: Bool = false
    var fontSizeScale: CGFloat?
    var fontSizeIsAbsolute: Bool = false
    var monospaceSizeQuirk: Bool = false
    var letterSpacing: CGFloat?
    var wordSpacing: CGFloat?
    var whiteSpace: CSSWhiteSpace? = nil
    var textWrapMode: CSSTextWrapMode? = nil
    var textTransform: CSSTextTransform? = nil
    var lineClamp: Int?
    var textOverflowEllipsis: Bool = false
    var wordBreak: CSSWordBreak?
    var overflowWrap: CSSOverflowWrap?
    var opacity: Double = 1.0
    var overflow: CSSOverflow = .visible
    var overflowX: CSSOverflow?
    var overflowY: CSSOverflow?
    var visibility: CSSVisibility = .visible
    var visibilitySpecified: Bool = false
    var objectFit: CSSObjectFit = .fill
    var objectPosition: CSSBackgroundPosition = CSSBackgroundPosition()
    var pointerEvents: CSSPointerEvents = .auto
    var position: CSSPosition = .static
    var top: CGFloat?
    var right: CGFloat?
    var bottom: CGFloat?
    var left: CGFloat?
    var logicalInlineInsets: UInt8 = 0
    var insetExtras: CSSInsetExtras?
    var zIndex: Int?
    var isolationIsolate: Bool = false
    var mixBlendMode: String? = nil
    var willChangeStackingContext: Bool = false
    var transformIsSet: Bool = false
    var filterIsSet: Bool = false
    var willChangeContainingBlock: Bool = false
    var contain: CSSContain = []
    var containerType: UInt8 = 0
    var containerNames: [String] = []
    var transform: CSSTransform = CSSTransform()
    var transformOrigin: CSSTransformOrigin = CSSTransformOrigin()
    var transformRendering: CSSTransformRendering = CSSTransformRendering()
    var boxSizing: CSSBoxSizing = .contentBox
    var outline: CSSOutline = CSSOutline()
    var borderImage: CSSBorderImage = CSSBorderImage()
    var filter: CSSFilter = CSSFilter()
    var backdropFilter: CSSFilter = CSSFilter()
    var boxShadow: CSSBoxShadow?
    var boxShadows: [CSSBoxShadow] = []
    var dropShadows: [CSSBoxShadow] = []
    var clipPath: CSSBasicShape?
    var clipRect: CSSClipRect?
    var maskImage: CSSMaskSource?
    var transition: CSSTransition?
    var transitions: [CSSTransition] = []
    var animations: [CSSAnimation] = []
    var animationsSampled: Bool = false
    var inDisplayNoneSubtree: Bool = false
    var cursor: CSSCursor = .auto
    var webkitOverflowScrolling: CSSOverflowScrolling = .auto
    var scrollSnapType: CSSScrollSnapType = .none
    var scrollSnapAlign: CSSScrollSnapAlign = .none
    var scrollSnapAlignInline: CSSScrollSnapAlign = .none
    var scrollSnapStopAlways: Bool = false
    var scrollMargin: CSSScrollSpacing = .zero
    var scrollPadding: CSSScrollSpacing = .zero
    /// `touch-action` (Pointer Events 3 §9): `CSSTouchAction` bits; `.auto` = every behaviour.
    var touchAction: CSSTouchAction = .auto
    var gridTemplateColumns: [CSSGridTrack] = []
    var gridTemplateRows: [CSSGridTrack] = []
    var gridColumn: CSSGridPlacement?
    var gridRow: CSSGridPlacement?
    var gridExtras: CSSGridExtras?
    var verticalAlign: CSSVerticalAlign = .baseline
    var verticalAlignLength: CGFloat?
    var verticalAlignPercent: CGFloat?
    var fill: Color?
    var fillCurrentColor: Bool = false
    var stroke: Color?
    var strokeCurrentColor: Bool = false
    var strokeWidthCSS: CGFloat?
    var userSelect: CSSUserSelect = .auto
    var appearanceNone: Bool = false
    var nativeControlLook: Bool = false
    var cssFloat: CSSFloat = .none
    var clear: CSSClear = .none
    var listStyleType: String?
    var skippedContentKind: UInt8 = 0
    var contentVisibility: UInt8 = 0
    var listStylePosition: CSSListStylePosition?
    var listStyleImage: String?
    var markerPseudo: PseudoElementStyle?
    var beforeContent: String?
    var afterContent: String?
    var beforePseudo: PseudoElementStyle?
    var afterPseudo: PseudoElementStyle?
    var placeholderColor: Color?
    var placeholderOpacity: CGFloat?
    var markerColor: Color?
    var markerFontSize: CGFloat?
    var markerContent: String?
    var contentValue: String?
    var contentItems: CSSContentValue?
    var counterReset: [CSSCounterDirective]?
    var counterIncrement: [CSSCounterDirective]?
    var counterSet: [CSSCounterDirective]?
    var quotes: CSSQuotes?
    var justifyItems: CSSJustifyItems = .stretch
    var justifySelf: CSSJustifyItems = .auto
    var alignSafety: CSSAlignSafety = []
    var gridAutoRows: [CSSGridTrack] = []
    var gridAutoColumns: [CSSGridTrack] = []
    var gridAutoFlow: CSSGridAutoFlow = .row
    var gridTemplateAreas: [[String]] = []
    var gridAreaName: String?
    var gridColumnsAutoRepeat: CSSGridAutoRepeat = .none
    var gridColumnsAutoRepeatTracks: [CSSGridTrack] = []
    var textIndent: CGFloat = 0
    var textIndentPercent: CGFloat?
    var textIndentSpecified: Bool = false
    var textIndentHanging: Bool = false
    var textIndentEachLine: Bool = false
    var tabSize: CGFloat?
    var tabSizeIsLength: Bool = false
    var textAlignLogical: CSSTextAlignLogical?
    var textAlignWebkitCenter: Bool = false
    var textAlignLast: CSSTextAlignLast?
    var textAlignLastSpecified: Bool = false
    var direction: CSSDirection?
    var unicodeBidi: CSSUnicodeBidi = .normal
    var lineBreak: CSSLineBreak?
    var hyphens: CSSHyphens?
    var rubyPositionUnder: Bool?
    var fontKerning: CSSFontKerning?
    var textRendering: CSSTextRendering?
    var fontVariantCaps: CSSFontVariantCaps?
    var fontVariantLigatures: CSSFontVariantLigatures?
    var fontVariantNumeric: [String]?
    var fontFeatureSettings: [CSSFontFeatureSetting]?
    var fontSizeAdjust: CSSFontSizeAdjust?
    var borderCollapse: Bool = false
    var borderSpacingX: CGFloat = 0
    var borderSpacingY: CGFloat = 0
    var borderCollapseSpecified: Bool = false
    var borderSpacingSpecified: Bool = false
    var tableLayoutFixed: Bool = false
    var captionSideBottom: Bool?
    var emptyCellsHide: Bool?

    /// Content equality, field by field (class references by identity). What the interner and the
    /// incremental builders' change sets use. Through pointers: a by-value parameter copied the whole
    /// block (and retained every reference) per call.
    static func sameContent(_ a: UnsafePointer<ResolvedStyleFields>, _ b: UnsafePointer<ResolvedStyleFields>) -> Bool {
        true
            && _rsEq(a.pointee.display, b.pointee.display)
            && _rsEq(a.pointee.computedDisplay, b.pointee.computedDisplay)
            && _rsEq(a.pointee.depthCappedDisplay, b.pointee.depthCappedDisplay)
            && _rsEq(a.pointee.flexDirection, b.pointee.flexDirection)
            && _rsEq(a.pointee.flexWrap, b.pointee.flexWrap)
            && _rsEq(a.pointee.justifyContent, b.pointee.justifyContent)
            && _rsEq(a.pointee.alignItems, b.pointee.alignItems)
            && _rsEq(a.pointee.flexGrow, b.pointee.flexGrow)
            && _rsEq(a.pointee.flexShrink, b.pointee.flexShrink)
            && _rsEq(a.pointee.flexBasis, b.pointee.flexBasis)
            && _rsEq(a.pointee.alignSelf, b.pointee.alignSelf)
            && _rsEq(a.pointee.alignContent, b.pointee.alignContent)
            && _rsEq(a.pointee.order, b.pointee.order)
            && _rsEq(a.pointee.gap, b.pointee.gap)
            && _rsEq(a.pointee.rowGap, b.pointee.rowGap)
            && _rsEq(a.pointee.columnGap, b.pointee.columnGap)
            && _rsEq(a.pointee.rowGapPercent, b.pointee.rowGapPercent)
            && _rsEq(a.pointee.columnGapPercent, b.pointee.columnGapPercent)
            && _rsEq(a.pointee.width, b.pointee.width)
            && _rsEq(a.pointee.height, b.pointee.height)
            && _rsEq(a.pointee.minWidth, b.pointee.minWidth)
            && _rsEq(a.pointee.maxWidth, b.pointee.maxWidth)
            && _rsEq(a.pointee.minHeight, b.pointee.minHeight)
            && _rsEq(a.pointee.maxHeight, b.pointee.maxHeight)
            && _rsEq(a.pointee.widthPercent, b.pointee.widthPercent)
            && _rsEq(a.pointee.heightPercent, b.pointee.heightPercent)
            && _rsEq(a.pointee.minWidthPercent, b.pointee.minWidthPercent)
            && _rsEq(a.pointee.maxWidthPercent, b.pointee.maxWidthPercent)
            && _rsEq(a.pointee.minHeightPercent, b.pointee.minHeightPercent)
            && _rsEq(a.pointee.maxHeightPercent, b.pointee.maxHeightPercent)
            && _rsEq(a.pointee.widthSizing, b.pointee.widthSizing)
            && _rsEq(a.pointee.minWidthSizing, b.pointee.minWidthSizing)
            && _rsEq(a.pointee.maxWidthSizing, b.pointee.maxWidthSizing)
            && _rsEq(a.pointee.heightSizing, b.pointee.heightSizing)
            && _rsEq(a.pointee.widthCalcExpr, b.pointee.widthCalcExpr)
            && _rsEq(a.pointee.heightCalcExpr, b.pointee.heightCalcExpr)
            && _rsEq(a.pointee.minWidthCalcExpr, b.pointee.minWidthCalcExpr)
            && _rsEq(a.pointee.maxWidthCalcExpr, b.pointee.maxWidthCalcExpr)
            && _rsEq(a.pointee.minHeightCalcExpr, b.pointee.minHeightCalcExpr)
            && _rsEq(a.pointee.maxHeightCalcExpr, b.pointee.maxHeightCalcExpr)
            && _rsEq(a.pointee.aspectRatio, b.pointee.aspectRatio)
            && _rsEq(a.pointee.aspectRatioAuto, b.pointee.aspectRatioAuto)
            && _rsEq(a.pointee.imageRenderingValue, b.pointee.imageRenderingValue)
            && _rsEq(a.pointee.padding, b.pointee.padding)
            && _rsEq(a.pointee.margin, b.pointee.margin)
            && _rsEq(a.pointee.uaQuirkyMargins, b.pointee.uaQuirkyMargins)
            && _rsEq(a.pointee.paddingPercent, b.pointee.paddingPercent)
            && _rsEq(a.pointee.marginPercent, b.pointee.marginPercent)
            && _rsEq(a.pointee.marginAutoLeft, b.pointee.marginAutoLeft)
            && _rsEq(a.pointee.marginAutoRight, b.pointee.marginAutoRight)
            && _rsEq(a.pointee.marginAutoTop, b.pointee.marginAutoTop)
            && _rsEq(a.pointee.marginAutoBottom, b.pointee.marginAutoBottom)
            && _rsEq(a.pointee.border, b.pointee.border)
            && _rsEq(a.pointee.borderRadius, b.pointee.borderRadius)
            && _rsEq(a.pointee.color, b.pointee.color)
            && _rsEq(a.pointee.storedBackgroundColor, b.pointee.storedBackgroundColor)
            && _rsEq(a.pointee.backgroundColorIsCurrentColor, b.pointee.backgroundColorIsCurrentColor)
            && _rsEq(a.pointee.colorSchemeSupportsLight, b.pointee.colorSchemeSupportsLight)
            && _rsEq(a.pointee.colorSchemeSupportsDark, b.pointee.colorSchemeSupportsDark)
            && _rsEq(a.pointee.backgroundImageLayers, b.pointee.backgroundImageLayers)
            && _rsEq(a.pointee.backgroundSizes, b.pointee.backgroundSizes)
            && _rsEq(a.pointee.backgroundRepeats, b.pointee.backgroundRepeats)
            && _rsEq(a.pointee.backgroundPositions, b.pointee.backgroundPositions)
            && _rsEq(a.pointee.backgroundOrigins, b.pointee.backgroundOrigins)
            && _rsEq(a.pointee.backgroundClips, b.pointee.backgroundClips)
            && _rsEq(a.pointee.backgroundAttachments, b.pointee.backgroundAttachments)
            && _rsEq(a.pointee.backgroundBlendModes, b.pointee.backgroundBlendModes)
            && _rsEq(a.pointee.fontSize, b.pointee.fontSize)
            && _rsEq(a.pointee.fontWeight, b.pointee.fontWeight)
            && _rsEq(a.pointee.fontFamily, b.pointee.fontFamily)
            && _rsEq(a.pointee.fontStyle, b.pointee.fontStyle)
            && _rsEq(a.pointee.fontWeightNumber, b.pointee.fontWeightNumber)
            && _rsEq(a.pointee.fontStretch, b.pointee.fontStretch)
            && _rsEq(a.pointee.fontSynthesis, b.pointee.fontSynthesis)
            && _rsEq(a.pointee.fontSizeKeyword, b.pointee.fontSizeKeyword)
            && _rsEq(a.pointee.textAlign, b.pointee.textAlign)
            && _rsEq(a.pointee.textDecoration, b.pointee.textDecoration)
            && _rsEq(a.pointee.textShadows, b.pointee.textShadows)
            && _rsEq(a.pointee.textUnderlineOffset, b.pointee.textUnderlineOffset)
            && _rsEq(a.pointee.textUnderlinePosition, b.pointee.textUnderlinePosition)
            && _rsEq(a.pointee.textDecorationSkipInk, b.pointee.textDecorationSkipInk)
            && _rsEq(a.pointee.webkitTextFillColor, b.pointee.webkitTextFillColor)
            && _rsEq(a.pointee.webkitTextStrokeColor, b.pointee.webkitTextStrokeColor)
            && _rsEq(a.pointee.webkitTextStrokeWidth, b.pointee.webkitTextStrokeWidth)
            && _rsEq(a.pointee.lineHeight, b.pointee.lineHeight)
            && _rsEq(a.pointee.lineHeightMultiplier, b.pointee.lineHeightMultiplier)
            && _rsEq(a.pointee.lineHeightIsNormal, b.pointee.lineHeightIsNormal)
            && _rsEq(a.pointee.fontSizeScale, b.pointee.fontSizeScale)
            && _rsEq(a.pointee.fontSizeIsAbsolute, b.pointee.fontSizeIsAbsolute)
            && _rsEq(a.pointee.monospaceSizeQuirk, b.pointee.monospaceSizeQuirk)
            && _rsEq(a.pointee.letterSpacing, b.pointee.letterSpacing)
            && _rsEq(a.pointee.wordSpacing, b.pointee.wordSpacing)
            && _rsEq(a.pointee.whiteSpace, b.pointee.whiteSpace)
            && _rsEq(a.pointee.textWrapMode, b.pointee.textWrapMode)
            && _rsEq(a.pointee.textTransform, b.pointee.textTransform)
            && _rsEq(a.pointee.lineClamp, b.pointee.lineClamp)
            && _rsEq(a.pointee.textOverflowEllipsis, b.pointee.textOverflowEllipsis)
            && _rsEq(a.pointee.wordBreak, b.pointee.wordBreak)
            && _rsEq(a.pointee.overflowWrap, b.pointee.overflowWrap)
            && _rsEq(a.pointee.opacity, b.pointee.opacity)
            && _rsEq(a.pointee.overflow, b.pointee.overflow)
            && _rsEq(a.pointee.overflowX, b.pointee.overflowX)
            && _rsEq(a.pointee.overflowY, b.pointee.overflowY)
            && _rsEq(a.pointee.visibility, b.pointee.visibility)
            && _rsEq(a.pointee.visibilitySpecified, b.pointee.visibilitySpecified)
            && _rsEq(a.pointee.objectFit, b.pointee.objectFit)
            && _rsEq(a.pointee.objectPosition, b.pointee.objectPosition)
            && _rsEq(a.pointee.pointerEvents, b.pointee.pointerEvents)
            && _rsEq(a.pointee.position, b.pointee.position)
            && _rsEq(a.pointee.top, b.pointee.top)
            && _rsEq(a.pointee.right, b.pointee.right)
            && _rsEq(a.pointee.bottom, b.pointee.bottom)
            && _rsEq(a.pointee.left, b.pointee.left)
            && _rsEq(a.pointee.logicalInlineInsets, b.pointee.logicalInlineInsets)
            && _rsEq(a.pointee.insetExtras, b.pointee.insetExtras)
            && _rsEq(a.pointee.zIndex, b.pointee.zIndex)
            && _rsEq(a.pointee.isolationIsolate, b.pointee.isolationIsolate)
            && _rsEq(a.pointee.mixBlendMode, b.pointee.mixBlendMode)
            && _rsEq(a.pointee.willChangeStackingContext, b.pointee.willChangeStackingContext)
            && _rsEq(a.pointee.transformIsSet, b.pointee.transformIsSet)
            && _rsEq(a.pointee.filterIsSet, b.pointee.filterIsSet)
            && _rsEq(a.pointee.willChangeContainingBlock, b.pointee.willChangeContainingBlock)
            && _rsEq(a.pointee.contain, b.pointee.contain)
            && _rsEq(a.pointee.containerType, b.pointee.containerType)
            && _rsEq(a.pointee.containerNames, b.pointee.containerNames)
            && _rsEq(a.pointee.transform, b.pointee.transform)
            && _rsEq(a.pointee.transformOrigin, b.pointee.transformOrigin)
            && _rsEq(a.pointee.transformRendering, b.pointee.transformRendering)
            && _rsEq(a.pointee.boxSizing, b.pointee.boxSizing)
            && _rsEq(a.pointee.outline, b.pointee.outline)
            && _rsEq(a.pointee.borderImage, b.pointee.borderImage)
            && _rsEq(a.pointee.filter, b.pointee.filter)
            && _rsEq(a.pointee.backdropFilter, b.pointee.backdropFilter)
            && _rsEq(a.pointee.boxShadow, b.pointee.boxShadow)
            && _rsEq(a.pointee.boxShadows, b.pointee.boxShadows)
            && _rsEq(a.pointee.dropShadows, b.pointee.dropShadows)
            && _rsEq(a.pointee.clipPath, b.pointee.clipPath)
            && _rsEq(a.pointee.clipRect, b.pointee.clipRect)
            && _rsEq(a.pointee.maskImage, b.pointee.maskImage)
            && _rsEq(a.pointee.transition, b.pointee.transition)
            && _rsEq(a.pointee.transitions, b.pointee.transitions)
            && _rsEq(a.pointee.animations, b.pointee.animations)
            && _rsEq(a.pointee.animationsSampled, b.pointee.animationsSampled)
            && _rsEq(a.pointee.inDisplayNoneSubtree, b.pointee.inDisplayNoneSubtree)
            && _rsEq(a.pointee.cursor, b.pointee.cursor)
            && _rsEq(a.pointee.webkitOverflowScrolling, b.pointee.webkitOverflowScrolling)
            && _rsEq(a.pointee.scrollSnapType, b.pointee.scrollSnapType)
            && _rsEq(a.pointee.scrollSnapAlign, b.pointee.scrollSnapAlign)
            && _rsEq(a.pointee.scrollSnapAlignInline, b.pointee.scrollSnapAlignInline)
            && _rsEq(a.pointee.scrollSnapStopAlways, b.pointee.scrollSnapStopAlways)
            && _rsEq(a.pointee.scrollMargin, b.pointee.scrollMargin)
            && _rsEq(a.pointee.scrollPadding, b.pointee.scrollPadding)
            && _rsEq(a.pointee.touchAction, b.pointee.touchAction)
            && _rsEq(a.pointee.gridTemplateColumns, b.pointee.gridTemplateColumns)
            && _rsEq(a.pointee.gridTemplateRows, b.pointee.gridTemplateRows)
            && _rsEq(a.pointee.gridColumn, b.pointee.gridColumn)
            && _rsEq(a.pointee.gridRow, b.pointee.gridRow)
            && _rsEq(a.pointee.gridExtras, b.pointee.gridExtras)
            && _rsEq(a.pointee.verticalAlign, b.pointee.verticalAlign)
            && _rsEq(a.pointee.verticalAlignLength, b.pointee.verticalAlignLength)
            && _rsEq(a.pointee.verticalAlignPercent, b.pointee.verticalAlignPercent)
            && _rsEq(a.pointee.fill, b.pointee.fill)
            && _rsEq(a.pointee.fillCurrentColor, b.pointee.fillCurrentColor)
            && _rsEq(a.pointee.stroke, b.pointee.stroke)
            && _rsEq(a.pointee.strokeCurrentColor, b.pointee.strokeCurrentColor)
            && _rsEq(a.pointee.strokeWidthCSS, b.pointee.strokeWidthCSS)
            && _rsEq(a.pointee.userSelect, b.pointee.userSelect)
            && _rsEq(a.pointee.appearanceNone, b.pointee.appearanceNone)
            && _rsEq(a.pointee.nativeControlLook, b.pointee.nativeControlLook)
            && _rsEq(a.pointee.cssFloat, b.pointee.cssFloat)
            && _rsEq(a.pointee.clear, b.pointee.clear)
            && _rsEq(a.pointee.listStyleType, b.pointee.listStyleType)
            && _rsEq(a.pointee.skippedContentKind, b.pointee.skippedContentKind)
            && _rsEq(a.pointee.contentVisibility, b.pointee.contentVisibility)
            && _rsEq(a.pointee.listStylePosition, b.pointee.listStylePosition)
            && _rsEq(a.pointee.listStyleImage, b.pointee.listStyleImage)
            && _rsEq(a.pointee.markerPseudo, b.pointee.markerPseudo)
            && _rsEq(a.pointee.beforeContent, b.pointee.beforeContent)
            && _rsEq(a.pointee.afterContent, b.pointee.afterContent)
            && _rsEq(a.pointee.beforePseudo, b.pointee.beforePseudo)
            && _rsEq(a.pointee.afterPseudo, b.pointee.afterPseudo)
            && _rsEq(a.pointee.placeholderColor, b.pointee.placeholderColor)
            && _rsEq(a.pointee.placeholderOpacity, b.pointee.placeholderOpacity)
            && _rsEq(a.pointee.markerColor, b.pointee.markerColor)
            && _rsEq(a.pointee.markerFontSize, b.pointee.markerFontSize)
            && _rsEq(a.pointee.markerContent, b.pointee.markerContent)
            && _rsEq(a.pointee.contentValue, b.pointee.contentValue)
            && _rsEq(a.pointee.contentItems, b.pointee.contentItems)
            && _rsEq(a.pointee.counterReset, b.pointee.counterReset)
            && _rsEq(a.pointee.counterIncrement, b.pointee.counterIncrement)
            && _rsEq(a.pointee.counterSet, b.pointee.counterSet)
            && _rsEq(a.pointee.quotes, b.pointee.quotes)
            && _rsEq(a.pointee.justifyItems, b.pointee.justifyItems)
            && _rsEq(a.pointee.justifySelf, b.pointee.justifySelf)
            && _rsEq(a.pointee.alignSafety, b.pointee.alignSafety)
            && _rsEq(a.pointee.gridAutoRows, b.pointee.gridAutoRows)
            && _rsEq(a.pointee.gridAutoColumns, b.pointee.gridAutoColumns)
            && _rsEq(a.pointee.gridAutoFlow, b.pointee.gridAutoFlow)
            && _rsEq(a.pointee.gridTemplateAreas, b.pointee.gridTemplateAreas)
            && _rsEq(a.pointee.gridAreaName, b.pointee.gridAreaName)
            && _rsEq(a.pointee.gridColumnsAutoRepeat, b.pointee.gridColumnsAutoRepeat)
            && _rsEq(a.pointee.gridColumnsAutoRepeatTracks, b.pointee.gridColumnsAutoRepeatTracks)
            && _rsEq(a.pointee.textIndent, b.pointee.textIndent)
            && _rsEq(a.pointee.textIndentPercent, b.pointee.textIndentPercent)
            && _rsEq(a.pointee.textIndentSpecified, b.pointee.textIndentSpecified)
            && _rsEq(a.pointee.textIndentHanging, b.pointee.textIndentHanging)
            && _rsEq(a.pointee.textIndentEachLine, b.pointee.textIndentEachLine)
            && _rsEq(a.pointee.tabSize, b.pointee.tabSize)
            && _rsEq(a.pointee.tabSizeIsLength, b.pointee.tabSizeIsLength)
            && _rsEq(a.pointee.textAlignLogical, b.pointee.textAlignLogical)
            && _rsEq(a.pointee.textAlignWebkitCenter, b.pointee.textAlignWebkitCenter)
            && _rsEq(a.pointee.textAlignLast, b.pointee.textAlignLast)
            && _rsEq(a.pointee.textAlignLastSpecified, b.pointee.textAlignLastSpecified)
            && _rsEq(a.pointee.direction, b.pointee.direction)
            && _rsEq(a.pointee.unicodeBidi, b.pointee.unicodeBidi)
            && _rsEq(a.pointee.lineBreak, b.pointee.lineBreak)
            && _rsEq(a.pointee.hyphens, b.pointee.hyphens)
            && _rsEq(a.pointee.rubyPositionUnder, b.pointee.rubyPositionUnder)
            && _rsEq(a.pointee.fontKerning, b.pointee.fontKerning)
            && _rsEq(a.pointee.textRendering, b.pointee.textRendering)
            && _rsEq(a.pointee.fontVariantCaps, b.pointee.fontVariantCaps)
            && _rsEq(a.pointee.fontVariantLigatures, b.pointee.fontVariantLigatures)
            && _rsEq(a.pointee.fontVariantNumeric, b.pointee.fontVariantNumeric)
            && _rsEq(a.pointee.fontFeatureSettings, b.pointee.fontFeatureSettings)
            && _rsEq(a.pointee.fontSizeAdjust, b.pointee.fontSizeAdjust)
            && _rsEq(a.pointee.borderCollapse, b.pointee.borderCollapse)
            && _rsEq(a.pointee.borderSpacingX, b.pointee.borderSpacingX)
            && _rsEq(a.pointee.borderSpacingY, b.pointee.borderSpacingY)
            && _rsEq(a.pointee.borderCollapseSpecified, b.pointee.borderCollapseSpecified)
            && _rsEq(a.pointee.borderSpacingSpecified, b.pointee.borderSpacingSpecified)
            && _rsEq(a.pointee.tableLayoutFixed, b.pointee.tableLayoutFixed)
            && _rsEq(a.pointee.captionSideBottom, b.pointee.captionSideBottom)
            && _rsEq(a.pointee.emptyCellsHide, b.pointee.emptyCellsHide)
    }
}

@inline(__always) nonisolated private func _rsEq<T: Equatable>(_ a: T, _ b: T) -> Bool { a == b }
@inline(__always) nonisolated private func _rsEq<T: AnyObject>(_ a: T?, _ b: T?) -> Bool { a === b }
/// Types that are not `Equatable` (`CSSBorder`, `CSSBoxShadow`, `CSSTransition`, …): equal when
/// their bits are, copied into zeroed buffers (a struct copy leaves padding alone). References
/// inside compare by identity, so equal values parsed twice count as different — the interner
/// then just shares less; it never shares two different values.
@inline(never) nonisolated private func _rsEq<T>(_ a: T, _ b: T) -> Bool {
    let n = MemoryLayout<T>.stride
    guard n > 0 else { return true }
    return withUnsafeTemporaryAllocation(byteCount: 2 * n, alignment: 16) { buf -> Bool in
        let base = buf.baseAddress!
        memset(base, 0, 2 * n)
        let pa = (base).initializeMemory(as: T.self, repeating: a, count: 1)
        let pb = (base + n).initializeMemory(as: T.self, repeating: b, count: 1)
        defer { pa.deinitialize(count: 1); pb.deinitialize(count: 1) }
        return memcmp(base, base + n, n) == 0
    }
}

/// The copy-on-write block of one or more `ResolvedStyle`s.
nonisolated public final class ResolvedStyleStorage: @unchecked Sendable {
    /// The fields (a pointer: no exclusivity bookkeeping on reads/writes).
    @usableFromInline let p: UnsafeMutablePointer<ResolvedStyleFields>

    init(_ fields: ResolvedStyleFields) {
        p = .allocate(capacity: 1)
        p.initialize(to: fields)
    }

    @usableFromInline init(copying other: ResolvedStyleStorage) {
        p = .allocate(capacity: 1)
        p.initialize(from: other.p, count: 1)
    }

    deinit {
        p.deinitialize(count: 1)
        p.deallocate()
    }

    /// The block of `ResolvedStyle()` (the initial values); written styles copy it.
    @usableFromInline static let initial = ResolvedStyleStorage(ResolvedStyleFields())
}

nonisolated extension ResolvedStyle: CustomReflectable {
    /// The fields, not the storage reference (`String(describing:)`, the `@supports`
    /// reflection probe and `HYDRADOM_STYLE_BENCH_COMPARE` read styles through reflection).
    public var customMirror: Mirror {
        var children = Array(Mirror(reflecting: _s.p.pointee).children)
        children.append((label: "customProperties", value: customProperties as Any))
        return Mirror(self, children: children, displayStyle: .struct)
    }

    /// The two styles are one block (a copy of the other, or interned together).
    @inline(__always) public func sharesStorage(with other: ResolvedStyle) -> Bool { _s === other._s }

    /// Equal content (field by field; `PseudoElementStyle`s by identity).
    public static func sameContent(_ a: ResolvedStyle, _ b: ResolvedStyle) -> Bool {
        (a._s === b._s || ResolvedStyleFields.sameContent(a._s.p, b._s.p)) && a.customProperties == b.customProperties
    }

    /// Shares the block of an equal, already interned style (`ResolvedStyleInterner`).
    @inline(__always) public mutating func intern() {
        guard ResolvedStyleInterner.enabled else { return }
        _s = ResolvedStyleInterner.shared.intern(_s)
    }
}

/// Process-wide table of style blocks by content (see the header). Bounded: blocks only the
/// table still holds are dropped once it doubles (`purge`); `removeAll()` at navigation.
nonisolated public final class ResolvedStyleInterner: @unchecked Sendable {
    public static let shared = ResolvedStyleInterner()
    /// `HYDRADOM_STYLE_INTERN=0`: no interning (A/B).
    public static let enabled = ProcessInfo.processInfo.environment["HYDRADOM_STYLE_INTERN"] != "0"

    private let lock = NSLock()
    private var buckets: [Int: [ResolvedStyleStorage]] = [:]
    private var count = 0
    private var purgeAt = 4096
    /// Lookups / shared hits since launch (`HYDRADOM_STYLE_INTERN_DEBUG`, census lines).
    public private(set) var lookups = 0
    public private(set) var hits = 0

    /// A cheap hash of fields that tell most styles apart.
    private static func hash(_ p: UnsafePointer<ResolvedStyleFields>) -> Int {
        var h = Hasher()
        let f = p   // fields are read in place (`f.pointee.x`)
        h.combine(f.pointee.display)
        h.combine(f.pointee.position)
        h.combine(f.pointee.fontSize)
        h.combine(f.pointee.lineHeight)
        h.combine(f.pointee.width)
        h.combine(f.pointee.height)
        h.combine(f.pointee.margin.top); h.combine(f.pointee.margin.left); h.combine(f.pointee.margin.bottom)
        h.combine(f.pointee.padding.top); h.combine(f.pointee.padding.left)
        h.combine(f.pointee.fontWeightNumber)
        h.combine(f.pointee.fontFamily)
        h.combine(f.pointee.opacity)
        h.combine(f.pointee.zIndex)
        h.combine(f.pointee.border.topWidth); h.combine(f.pointee.border.leftWidth)
        h.combine(f.pointee.beforePseudo.map(ObjectIdentifier.init))
        h.combine(f.pointee.afterPseudo.map(ObjectIdentifier.init))
        h.combine(f.pointee.color)
        h.combine(f.pointee.storedBackgroundColor)
        h.combine(f.pointee.textAlign)
        h.combine(f.pointee.whiteSpace)
        h.combine(f.pointee.fontStyle)
        h.combine(f.pointee.visibility)
        h.combine(f.pointee.overflow)
        h.combine(f.pointee.flexDirection)
        h.combine(f.pointee.listStyleType)
        h.combine(f.pointee.backgroundImageLayers.count)
        h.combine(f.pointee.gridTemplateColumns.count)
        h.combine(f.pointee.textDecoration)
        return h.finalize()
    }

    /// The table's block equal to `s` (inserting `s` when there is none).
    public func intern(_ s: ResolvedStyleStorage) -> ResolvedStyleStorage {
        let key = Self.hash(s.p)
        lock.lock(); defer { lock.unlock() }
        lookups += 1
        if var list = buckets[key] {
            for c in list {
                if c === s { return s }
                if ResolvedStyleFields.sameContent(c.p, s.p) { hits += 1; return c }
            }
            if list.count >= 32 { list.removeFirst(); count -= 1 }
            list.append(s)
            buckets[key] = list
        } else {
            buckets[key] = [s]
        }
        count += 1
        if count > purgeAt { purge() }
        return s
    }

    /// Drops the blocks nothing but the table holds.
    private func purge() {
        var kept = 0
        for key in Array(buckets.keys) {
            guard var list = buckets[key] else { continue }
            var i = 0
            while i < list.count {
                if isKnownUniquelyReferenced(&list[i]) { list.remove(at: i) } else { i += 1 }
            }
            if list.isEmpty { buckets[key] = nil } else { buckets[key] = list; kept += list.count }
        }
        count = kept
        purgeAt = max(4096, kept * 2)
    }

    /// Drops every block nothing but the table holds (the watch model calls it after each
    /// render, once the previous generation's map is gone, so the table never keeps a dead
    /// generation alive). Returns the blocks kept.
    @discardableResult
    public func purgeUnreferenced() -> Int {
        lock.lock(); defer { lock.unlock() }
        purge()
        return count
    }

    /// Forgets every block (navigation; the live styles keep theirs).
    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        buckets = [:]
        count = 0
        purgeAt = 4096
    }

    /// Blocks in the table (logs).
    public var tableCount: Int { lock.lock(); defer { lock.unlock() }; return count }
}
