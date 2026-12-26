import Foundation
import CoreGraphics

// MARK: - CSS Flexbox layout (Flexbox 1 §9)
//
// `layoutFlexContainer` (CSSLayoutEngine.swift) is the entry point; it builds a
// `FlexLayoutState` and runs one function per §9 phase, in this order:
//
//   1. flexCollectItems            §4, §9.1   items, blockified / anonymous items, abspos children
//   2. flexDetermineBaseSizes      §9.2       available space, flex base + hypothetical main sizes
//   3. flexCollectLines            §9.3       line breaking
//   4. flexResolveFlexibleLengths  §9.7       grow / shrink
//   5. flexDetermineCrossSizes     §9.4 7-8   hypothetical cross sizes, line cross sizes
//   8. flexAlignContent            §9.4 15-16 container cross size, `align-content`, line positions
//   6. flexAlignMainAxis           §9.5       main-axis auto margins, `justify-content`, main-axis positions
//   7. flexAlignCrossAxis          §9.6       `align-items` / `align-self`, stretch, cross auto margins, baselines
//   9. flexPlaceItems              §9.4 11    physical frames, stretched re-layout, relative offsets
//      flexFinishContainer                   the container's own size, abspos children (§4.1 static position)
//
// Phase 8 runs before 6 and 7 because the line cross sizes it stretches are
// what cross-axis alignment aligns within. Phases 6-8 measure from main-start
// and cross-start (`FlexAxes`: `*-reverse`, `rtl`, `wrap-reverse`); phase 9
// turns that into physical coordinates (`flexBorderBoxOrigin`).
//
// Debug-frame note: every phase is its own function so the recursion path
// (layoutFlexContainer -> phase -> layoutNode -> ... -> layoutFlexContainer)
// only carries the orchestrator plus the one active phase, and `FlexItemInfo`
// is a class so `items[i].style.x` reads one field through the reference
// instead of copying the whole item (with its `ResolvedStyle`) into a stack
// temporary at every access site.

extension CSSLayoutEngine {
    /// `HYDRADOM_FLEX_REPLACED_STRETCH_LEGACY=1`: a single-line column's line grows to its widest
    /// item, and a replaced item's automatic minimum size ignores a stretched cross size (A/B).
    static let flexColumnLineLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FLEX_REPLACED_STRETCH_LEGACY"] == "1"

    /// One flex item (Flexbox §9.1) and the numbers each phase computes for it.
    nonisolated final class FlexItemInfo {
        let node: HNode
        let style: ResolvedStyle
        var hypotheticalMainSize: CGFloat
        /// §9.2.3: the flex base size (before the min/max clamp that makes it
        /// the hypothetical main size); §9.7 distributes free space from it.
        var flexBaseSize: CGFloat = 0
        var minMainSize: CGFloat
        var maxMainSize: CGFloat
        var crossSize: CGFloat
        var frozen: Bool = false
        var mainSize: CGFloat = 0
        /// Distance from the item's margin-box top to its first text baseline.
        var baseline: CGFloat = 0
        /// Phase 6: main-axis offset of the item's margin box from the content
        /// box's main-start edge (before the reverse mirroring of phase 9).
        var mainPosition: CGFloat = 0
        /// Phase 7: the item's resolved `align-self`.
        var effectiveAlign: CSSAlignItems = .stretch
        /// Phase 7: an `auto` margin in the cross axis (it overrides `align-self`).
        var crossMarginAuto: Bool = false
        /// Phase 7: cross offset of the margin box within its line.
        var crossOffset: CGFloat = 0
        /// Phase 7: used outer (margin-box) cross size.
        var actualCrossSize: CGFloat = 0
        /// Phase 8 (Align 3 §9.1): distance from the margin-box top to the
        /// last line box's baseline, for `last baseline` items.
        var lastBaseline: CGFloat = 0
        /// Phases 6-7: the used margins, physical — main-axis `auto` margins
        /// hold their share of the free space, cross-axis ones what they
        /// absorbed (§8.1, §9.5 step 12, §9.6 step 14). Phase 9 places the box
        /// with them and publishes them (`FlexItemUsedMargins`).
        var usedMargin = CSSEdgeInsets()
        /// Column containers: the layout that gave a content-sized item its flex base size — the width it was laid out
        /// at and the margin-box size. Phase 5 reuses it instead of laying the item out a second time at the same
        /// width.
        var contentLayout: (availableWidth: CGFloat, size: CGSize)?

        init(node: HNode, style: ResolvedStyle, hypotheticalMainSize: CGFloat,
             minMainSize: CGFloat, maxMainSize: CGFloat, crossSize: CGFloat) {
            self.node = node
            self.style = style
            self.hypotheticalMainSize = hypotheticalMainSize
            self.minMainSize = minMainSize
            self.maxMainSize = maxMainSize
            self.crossSize = crossSize
        }
    }

    /// One flex line (Flexbox §9.3).
    struct FlexLine {
        var itemIndices: [Int]
        var mainSize: CGFloat
        var crossSize: CGFloat = 0
        /// Phase 8: cross offset of the line from the content box's cross-start edge.
        var crossStart: CGFloat = 0
        /// Phase 8 (§9.4 step 8): the largest ascents and descents of the
        /// line's first- and last-baseline sharing groups (-1: no such group).
        var baselineAscent: CGFloat = -1
        var baselineDescent: CGFloat = -1
        var lastBaselineAscent: CGFloat = -1
        var lastBaselineDescent: CGFloat = -1
    }

    /// Everything the §9 phases share for one flex container.
    struct FlexLayoutState {
        let node: HNode
        let availableWidth: CGFloat
        let parentContentOrigin: CGPoint
        let depth: Int
        /// The definite cross size a stretching parent handed this container.
        let crossOverride: CGFloat?
        let box: BoxModel
        let contentWidth: CGFloat
        let contentOrigin: CGPoint
        let isRow: Bool
        let wraps: Bool
        let mainGap: CGFloat
        let crossGap: CGFloat

        // Phase 1
        var flexItems: [(node: HNode, style: ResolvedStyle)] = []
        var absoluteChildren: [(HNode, ResolvedStyle, CGPoint)] = []
        var absQueueMark: Int = 0
        // Phase 2
        var mainAxisAvailable: CGFloat = 0
        /// Whether the main-axis size is *definite* (see phase 2).
        var mainAxisDefinite: Bool = false
        var savedPercentBase: CGFloat?
        /// The container's definite content height, if any.
        var definiteContainerHeight: CGFloat?
        /// The container's min-height as a content-box size (0 when none).
        var containerMinContentHeight: CGFloat = 0
        /// Auto-height column: min/max-height as content-box sizes (§9.2 step 2).
        var indefiniteMainMin: CGFloat = 0
        var indefiniteMainMax: CGFloat = CGFloat.greatestFiniteMagnitude
        /// Column containers: the definite content height, if any (§9.2 step 2).
        var definiteColumnHeight: CGFloat?
        var items: [FlexItemInfo] = []
        // Phase 3
        var lines: [FlexLine] = []
        // Phase 6
        /// Max main-axis content size over the lines (column flex height).
        var maxMainExtent: CGFloat = 0
        /// The container's used content height (`flexUsedContentHeight`).
        var usedContentHeight: CGFloat = 0
        // Phase 8
        var containerCrossSize: CGFloat = 0
        var alignContentLineSpacing: CGFloat = 0
        /// Cross position just past the last line (incl. its trailing gap + spacing).
        var crossCursor: CGFloat = 0
    }

    // MARK: Setup

    func makeFlexLayoutState(_ node: HNode, style: ResolvedStyle, availableWidth: CGFloat,
                             parentContentOrigin: CGPoint, depth: Int,
                             crossOverride: CGFloat?) -> FlexLayoutState {
        let box = resolveBoxModel(style: style, availableWidth: availableWidth)
        // Responsive clamping — same as block containers: when an explicit width
        // exceeds the available space, clamp to fit (prevents horizontal overflow on mobile).
        let fitWidth = max(0, availableWidth - box.marginLeft - box.marginRight
            - box.borderLeft - box.borderRight - box.paddingLeft - box.paddingRight)
        let contentWidth = box.hasDeclaredWidth
            ? box.contentWidth
            : max(box.minContentWidth, min(box.contentWidth, fitWidth))
        let contentOriginX = parentContentOrigin.x + box.marginLeft + box.borderLeft + box.paddingLeft
        let contentOriginY = parentContentOrigin.y + box.marginTop + box.borderTop + box.paddingTop
        let contentOrigin = CGPoint(x: contentOriginX, y: contentOriginY)

        if Self.rnLayoutDebug { print("[LD] layoutFlexContainer \(dbgName(node)) pco=\(parentContentOrigin) availW=\(availableWidth) depth=\(depth)") }
        let isRow = style.flexDirection == .row || style.flexDirection == .rowReverse
        let wraps = style.flexWrap == .wrap || style.flexWrap == .wrapReverse

        // Align 3 §8.3: a percentage gap resolves against the content box in
        // its own axis; against an indefinite height a row gap is 0.
        let columnGap = style.usedColumnGap(percentBase: contentWidth)
        let rowGap = style.usedRowGap(percentBase: definiteContentHeight(style: style, box: box,
                                                                        contentWidth: crossOverride == nil ? contentWidth : nil,
                                                                        forPercentages: false))
        let mainGap = isRow ? columnGap : rowGap
        let crossGap = isRow ? rowGap : columnGap

        return FlexLayoutState(node: node, availableWidth: availableWidth,
                               parentContentOrigin: parentContentOrigin, depth: depth,
                               crossOverride: crossOverride, box: box,
                               contentWidth: contentWidth, contentOrigin: contentOrigin,
                               isRow: isRow, wraps: wraps, mainGap: mainGap, crossGap: crossGap)
    }

    // MARK: Phase 1 — flex items (§4, §9.1)

    func flexCollectItems(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        // Collect flex children (skip absolute/fixed, display:none)
        // NOTE: do NOT reverse the item order here for row-reverse/column-reverse.
        // Phase 9 maps main-start to the physical edge (`FlexAxes.mainMirrored`,
        // `flexBorderBoxOrigin`);
        // reversing the array as well applied the reversal twice and cancelled it
        // out, so `flex-direction: *-reverse` rendered exactly like the forward
        // direction. Mirroring alone is the correct model: it also makes
        // justify-content (flex-start packs at the main-*end* edge for -reverse)
        // come out right.
        let orderedChildren = orderedFlexChildren(of: s.node, styleMap: styleMap, reversed: false)
        // Flex item sizing reads the items' margins and paddings straight off
        // the style map, so resolve their width-dependent values first.
        resolveWidthDependentValues(ofChildren: orderedChildren, containingWidth: s.contentWidth,
                                    depth: s.depth + 1)
        s.absQueueMark = deferredAbsolutes.count
        let contentOrigin = s.contentOrigin

        for child in orderedChildren {
            flexBlockifyItem(child)
            let childStyle = styleMap[child.id]?.style ?? ResolvedStyle()
            if childStyle.display == .none { continue }
            if childStyle.position == .absolute || childStyle.position == .fixed {
                s.absoluteChildren.append((child, childStyle, contentOrigin))
                continue
            }
            // display:contents — children participate directly in flex layout
            if childStyle.display == .contents {
                // Display 3 §2.5: nested `display: contents` boxes (a shadow host's
                // slots) are flattened too, in flat-tree order.
                var pending: [HNode] = child.flatTreeChildren.reversed()
                while let grandchild = pending.popLast() {
                    flexBlockifyItem(grandchild)
                    let gcStyle = styleMap[grandchild.id]?.style ?? ResolvedStyle()
                    if gcStyle.display == .none { continue }
                    if gcStyle.display == .contents, grandchild.nodeType == .element {
                        pending.append(contentsOf: grandchild.flatTreeChildren.reversed())
                        continue
                    }
                    if gcStyle.position == .absolute || gcStyle.position == .fixed {
                        s.absoluteChildren.append((grandchild, gcStyle, contentOrigin))
                        continue
                    }
                    if grandchild.nodeType == .text, let text = grandchild.textContent, isHTMLWhitespaceOnly(text) { continue }
                    if grandchild.nodeType == .comment { continue }
                    s.flexItems.append((grandchild, gcStyle))
                }
                continue
            }
            // Skip whitespace-only text nodes — they don't participate in flex layout
            if child.nodeType == .text, let text = child.textContent, isHTMLWhitespaceOnly(text) {
                continue
            }
            if child.nodeType == .comment { continue }
            s.flexItems.append((child, childStyle))
        }
    }

    /// Display 3 §2.7 / Flexbox 1 §4: a flex item's `display` is blockified, in place on the shared style box like
    /// `blockifyItem` does for grid items (the cascade only rewrites `computedDisplay`). An `inline-block` item (a
    /// `<button>`'s UA display) went through `layoutInlineBlock`, which shrink-wraps its line boxes; the flex stretch
    /// then widened the box but not its lines, so a centred label stayed at the shrunk width's start.
    /// `HYDRADOM_FLEX_ITEM_BLOCKIFY_LEGACY=1` = items keep `inline-*`.
    @inline(never)
    func flexBlockifyItem(_ child: HNode) {
        guard !Self.flexItemBlockifyLegacy, child.nodeType == .element, let boxed = styleMap[child.id] else { return }
        let st = boxed.style
        guard st.position != .absolute, st.position != .fixed else { return }
        let before = st.display
        switch before {
        case .inline, .inlineBlock: boxed.style.display = .block
        case .inlineFlex: boxed.style.display = .flex
        case .inlineGrid: boxed.style.display = .grid
        case .inlineTable: boxed.style.display = .table
        default: return
        }
        if Self.flexItemBlockifyDebug {
            print("[FlexBlockify] \(child.tagName ?? "?")#\(child.attributes["id"] ?? "") \(before) -> \(boxed.style.display)")
        }
    }

    nonisolated static let flexItemBlockifyLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_FLEX_ITEM_BLOCKIFY_LEGACY"] == "1"
    nonisolated static let flexItemBlockifyDebug =
        ProcessInfo.processInfo.environment["HYDRADOM_FLEX_ITEM_BLOCKIFY_DEBUG"] == "1"

    // MARK: Phase 2 — available space, flex base size, hypothetical main size (§9.2)

    func flexDetermineBaseSizes(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        let isRow = s.isRow
        let box = s.box
        let contentWidth = s.contentWidth
        let depth = s.depth

        // For column flex: use explicit height, or fall back to min-height for
        // justify-content/align-items centering. Without this, containers with
        // only min-height (e.g. min-height:100vh) would have infinite main axis,
        // making centering impossible.
        //
        // `mainAxisDefinite`: a column flex container with no explicit height
        // (and no min-height) has an indefinite main size: it is sized to its
        // content, so there is no free space to distribute. `mainAxisAvailable`
        // is then `greatestFiniteMagnitude`, which is still `.isFinite`, so
        // arithmetic on it silently produces ~1e308 offsets that later get
        // clamped to 0 by the frame sanitiser in computeLayout() — whole
        // subtrees landing at y = 0.
        if isRow {
            s.mainAxisAvailable = contentWidth
            s.mainAxisDefinite = true
        } else {
            let vertEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
            if let explicitH = resolveHeightAgainstCB(style: style) {
                s.mainAxisAvailable = style.boxSizing == .borderBox ? max(0, explicitH - vertEdge) : explicitH
                s.mainAxisDefinite = true
            } else if s.crossOverride == nil, let ratioH = flexColumnRatioMainSize(s, style: style) {
                // Sizing 4 §5.2: an `aspect-ratio` column with a definite width has a
                // definite main size, the ratio's height clamped by min/max-height
                // (WebKit: `flex: 1` fills it; `HYDRADOM_ASPECT_PERCENT_BASE_LEGACY=1` = indefinite).
                s.mainAxisAvailable = ratioH
                s.mainAxisDefinite = true
            } else if let stretched = s.crossOverride {
                // Flexbox §9.4 step 11 / §9.8.1: a column container stretched by its parent (a row flex line or a grid
                // area) lays its contents out again with that size as its definite height — its main size — so
                // `justify-content` distributes the free space in it.
                s.mainAxisAvailable = stretched
                s.mainAxisDefinite = true
            } else {
                // §9.2 step 2: an auto-height column is as tall as its content clamped by min/max-height. Lines break
                // at the max-height; the main size the items flex into is settled per line after line breaking
                // (`flexSettleIndefiniteColumnMainSize`). It used to be the min-height itself, so content taller than a
                // min-height shrank into it and a max-height was ignored.
                let minH = resolveMinHeightAgainstCB(style: style)
                let adjustedMinH = (style.boxSizing == .borderBox && minH > 0) ? max(0, minH - vertEdge) : minH
                var maxH = resolveMaxHeightAgainstCB(style: style)
                if style.boxSizing == .borderBox, maxH < CGFloat.greatestFiniteMagnitude {
                    maxH = max(0, maxH - vertEdge)
                }
                s.indefiniteMainMin = adjustedMinH
                s.indefiniteMainMax = maxH
                s.mainAxisAvailable = maxH < CGFloat.greatestFiniteMagnitude ? max(maxH, adjustedMinH)
                                                                             : CGFloat.greatestFiniteMagnitude
                s.mainAxisDefinite = false
            }
        }

        // The container's min-height as a content-box size, against the
        // container's own containing block (phase 8 needs it after the switch
        // below).
        do {
            let vertEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
            let minH = resolveMinHeightAgainstCB(style: style)
            s.containerMinContentHeight = (style.boxSizing == .borderBox && minH > 0) ? max(0, minH - vertEdge) : minH
        }

        // Flex items resolve percentage heights against this container's definite content height.
        s.savedPercentBase = percentHeightBase
        // A stretched container's height is definite too (§9.8.1).
        // An `aspect-ratio` height (`definiteContentHeight` given the width) yields to
        // the stretched size a parent hands the container (`crossOverride`).
        let ratioWidth: CGFloat? = s.crossOverride == nil ? contentWidth : nil
        percentHeightBase = definiteContentHeight(style: style, box: box, contentWidth: ratioWidth) ?? (isRow ? nil : s.crossOverride)
        // The container's own definite height; it differs from the percentage base
        // only for an auto-height `aspect-ratio` box (`definiteContentHeight`).
        let definiteOwnHeight = style.aspectRatio == nil ? percentHeightBase
            : definiteContentHeight(style: style, box: box, contentWidth: ratioWidth, forPercentages: false)
                ?? (isRow ? nil : s.crossOverride)
        s.definiteContainerHeight = definiteOwnHeight
        s.definiteColumnHeight = isRow ? nil : definiteOwnHeight

        // The container's definite inner main size, the base of percentage
        // flex bases (nil: indefinite).
        let definiteMainSize: CGFloat? = isRow ? contentWidth : s.definiteColumnHeight
        var items: [FlexItemInfo] = []
        items.reserveCapacity(s.flexItems.count)
        for (child, childStyle) in s.flexItems {
            var hypothetical: CGFloat
            let minMain: CGFloat
            let maxMain: CGFloat

            // §9.2.3: the flex base size. A percentage of an indefinite main size behaves as `content`, and `content`
            // ignores the specified size (§7.2.1, 07-2).
            let usesContentBasis: Bool
            switch childStyle.flexBasis {
            case .length(let px):
                hypothetical = px; usesContentBasis = false
            case .percent(let pct):
                if let base = definiteMainSize {
                    hypothetical = base * pct; usesContentBasis = false
                } else {
                    hypothetical = 0; usesContentBasis = true
                }
            case .auto:
                let specified = isRow ? resolveWidth(style: childStyle, availableWidth: contentWidth)
                                      : resolveHeightAgainstCB(style: childStyle)
                if let specified {
                    hypothetical = specified; usesContentBasis = false
                } else {
                    hypothetical = 0; usesContentBasis = true
                }
            case .content:
                hypothetical = 0; usesContentBasis = true
            }
            // A preferred aspect ratio (a replaced element's natural ratio or
            // `aspect-ratio`) and the item's definite inner cross size, if any.
            let ratio = flexPreferredAspectRatio(child, style: childStyle)
            let definiteCross: CGFloat? = ratio == nil ? nil
                : flexDefiniteInnerCrossSize(child, style: childStyle, container: style, s: s,
                                             specifiedOnly: false)
            var contentLayout: (availableWidth: CGFloat, size: CGSize)?
            if usesContentBasis {
                if let ratio, let definiteCross {
                    // §9.2.3 B: the base size comes from the used cross size through the ratio.
                    hypothetical = flexTransferredMainSize(definiteCross, ratio: ratio,
                                                           style: childStyle, isRow: isRow)
                } else if !isRow, let laid = flexColumnItemContentLayout(child, container: style,
                                                                         contentWidth: contentWidth, depth: depth) {
                    // §9.2.3 E, column: the item laid out at its used cross size.
                    hypothetical = laid.main
                    contentLayout = laid.layout
                } else {
                    hypothetical = flexContentMainSize(child, style: childStyle, isRow: isRow,
                                                       contentWidth: contentWidth, depth: depth)
                }
            }

            if isRow {
                maxMain = resolveMaxWidth(style: childStyle, availableWidth: contentWidth)
                if childStyle.minWidth != nil || childStyle.minWidthPercent != nil || childStyle.minWidthCalcExpr != nil {
                    minMain = resolveMinWidth(style: childStyle, availableWidth: contentWidth)
                } else {
                    minMain = flexAutomaticMinimumSize(child, style: childStyle, container: style, s: s,
                                                       ratio: ratio, maxMain: maxMain,
                                                       contentMain: usesContentBasis && definiteCross == nil ? hypothetical : nil)
                }
            } else {
                maxMain = resolveMaxHeightAgainstCB(style: childStyle)
                if childStyle.minHeight != nil || childStyle.minHeightPercent != nil || childStyle.minHeightCalcExpr != nil {
                    minMain = resolveMinHeightAgainstCB(style: childStyle)
                } else {
                    minMain = flexAutomaticMinimumSize(child, style: childStyle, container: style, s: s,
                                                       ratio: ratio, maxMain: maxMain,
                                                       contentMain: usesContentBasis && definiteCross == nil ? hypothetical : nil)
                }
            }

            let item = FlexItemInfo(
                node: child, style: childStyle,
                hypotheticalMainSize: clampDimension(hypothetical, min: minMain, max: maxMain),
                minMainSize: minMain, maxMainSize: maxMain,
                crossSize: 0
            )
            item.flexBaseSize = hypothetical
            item.contentLayout = contentLayout
            items.append(item)
        }
        s.items = items
    }

    /// §9.2.3 E: the content-based flex base size, in the item's main-size
    /// convention (content box for `box-sizing: content-box`). Row: the
    /// max-content width, unwrapped (case 407). Column: the height the item's
    /// content takes at the container's width.
    func flexContentMainSize(_ child: HNode, style childStyle: ResolvedStyle, isRow: Bool,
                             contentWidth: CGFloat, depth: Int) -> CGFloat {
        if isRow {
            // CSS Flexbox §9.2.3 E: the flex base size of an item with
            // `flex-basis: auto` and an `auto` width is its **max-content**
            // size. `measureIntrinsicSize` is constrained by the container, so
            // it returned the size the item takes *after* wrapping — free space
            // then looked positive and the item could never be grown or shrunk
            // from its real content size (case 407: a 24-char token in a 44 px
            // row flexbox came out 39 px wide).
            if child.nodeType == .text {
                return flexTextItemMaxContentWidth(child)
            }
            // The content's size, never the specified width (`flex-basis:
            // content` ignores it; with `auto` there is none).
            var size = measureMaxContentWidth(child, style: childStyle, depth: depth + 1,
                                              ignoringSpecifiedWidth: true)
            // Phase 9 adds padding+border back for content-box items
            // (mainBoxExtra). Since intrinsic measurement already includes
            // padding+border, convert to content-box to avoid double-counting.
            if childStyle.boxSizing == .contentBox {
                let bL = childStyle.border.leftWidth ?? childStyle.border.width
                let bR = childStyle.border.rightWidth ?? childStyle.border.width
                let edgeH = childStyle.padding.left + childStyle.padding.right + bL + bR
                size = max(0, size - edgeH)
            }
            return size
        }
        // `measureIntrinsicSize` is the margin box; a content-box item's main
        // size is its content height (phase 9 adds padding+border back), so a
        // padded column item used to get its padding twice.
        let itemMarginV = childStyle.margin.top + childStyle.margin.bottom
        let intrinsic: CGSize
        if childStyle.height != nil || childStyle.heightPercent != nil || childStyle.heightCalcExpr != nil {
            // The content height, not the specified one (`flex-basis: content`,
            // §4.5's content size suggestion; m06b).
            var unsized = childStyle
            unsized.height = nil
            unsized.heightPercent = nil
            unsized.heightCalcExpr = nil
            intrinsic = measureIntrinsicSize(child, style: unsized, availableWidth: contentWidth, depth: depth + 1)
        } else {
            intrinsic = measureIntrinsicSize(child, style: childStyle, availableWidth: contentWidth, depth: depth + 1)
        }
        var size = max(0, intrinsic.height - itemMarginV)
        if childStyle.boxSizing == .contentBox {
            size = max(0, size - flexMainEdges(childStyle, isRow: false))
        }
        return size
    }

    /// The width a column container's item is laid out at: the container's content width when it stretches; its
    /// fit-content (shrink-to-fit) width otherwise — `align-self` other than `stretch`, or an `auto` cross margin (§9.4
    /// step 11 / §8.1, centred) — unrounded like every other shrink-to-fit box (05-19; 07-25: a09a 12.02, not 13). A
    /// definite width needs no shrinking. Shared by phase 2 and phase 5.
    @inline(never)
    func flexColumnItemLayoutWidth(_ child: HNode, style st: ResolvedStyle, container: ResolvedStyle,
                                   contentWidth: CGFloat, depth: Int) -> CGFloat {
        let effectiveAlign = flexEffectiveAlign(st, container: container)
        let (autoStart, autoEnd) = crossAxisAutoMargins(child, isRow: false)
        guard effectiveAlign != .stretch || autoStart || autoEnd else { return contentWidth }
        return min(shrinkToFitMarginBoxWidth(child, style: st, availableWidth: contentWidth,
                                             depth: depth + 1) ?? contentWidth, contentWidth)
    }

    /// Flexbox §9.2.3 E in a column container: the flex base size of a content-sized item is its height when it is
    /// **laid out** at its used cross size — what WebKit does (`RenderFlexibleBox:: computeFlexBaseSizeForChild` lays
    /// the child out and reads its logical height). `measureIntrinsicSize` re-derived that height from a separate
    /// estimate, which never saw a replaced box nested in inline boxes: a reference article infobox's logo row (`td >
    /// div > div(inline) > span > a > img`) measured 15 instead of 93, so every later row sat 78 px high. Phase 5
    /// reuses this layout (`FlexItemInfo.contentLayout`). nil (the estimate stays) for text, replaced items and an item
    /// with a specified height (`flex-basis: content` ignores it; the layout would not).
    @inline(never)
    func flexColumnItemContentLayout(_ child: HNode, container: ResolvedStyle, contentWidth: CGFloat,
                                     depth: Int) -> (main: CGFloat, layout: (availableWidth: CGFloat, size: CGSize))? {
        guard let width = flexColumnContentLayoutWidth(child, container: container, contentWidth: contentWidth,
                                                       depth: depth) else { return nil }
        let pin = flexPinColumnWidth(child, marginBoxWidth: width, contentWidth: contentWidth)
        let size = layoutNode(child, availableWidth: width, parentContentOrigin: .zero, depth: depth + 1)
        if let pin { flexUnpinUsedWidth(pin) }
        return (flexColumnMainFromLayout(child, size: size), (width, size))
    }

    /// Out of line so no `ResolvedStyle` copy stays on the layout recursion.
    @inline(never)
    private func flexColumnContentLayoutWidth(_ child: HNode, container: ResolvedStyle,
                                              contentWidth: CGFloat, depth: Int) -> CGFloat? {
        guard child.nodeType == .element, !usesReplacedSizing(child),
              let st = styleMap[child.id]?.style,
              st.height == nil, st.heightSizing == nil
        else { return nil }
        // Retail page fix: a percentage height of an indefinite container (`percentHeightBase` nil) behaves as `auto`
        // (CSS 2.2 §10.5), so the item is laid out like an auto-height one. It used to go to `measureIntrinsicSize`,
        // whose height estimate missed a block inside an inline box: a retail site's carousel slide (`h-full` column
        // item > `<span>` > block > picture) measured 0–12 px and clipped its banner. A/B
        // `HYDRADOM_FLEX_COLUMN_PERCENT_AUTO_LEGACY=1`.
        if st.heightPercent != nil || st.heightCalcExpr != nil {
            guard percentHeightBase == nil, !Self.flexColumnPercentAutoLegacy else { return nil }
        }
        return flexColumnItemLayoutWidth(child, style: st, container: container,
                                         contentWidth: contentWidth, depth: depth)
    }

    /// `HYDRADOM_FLEX_COLUMN_PERCENT_AUTO_LEGACY=1`: a column item whose percentage height cannot resolve gets its content
    /// size from the intrinsic estimate, as before retail page fix.
    nonisolated static let flexColumnPercentAutoLegacy =
        ProcessInfo.processInfo.environment["HYDRADOM_FLEX_COLUMN_PERCENT_AUTO_LEGACY"] == "1"

    /// An auto-height column container's `aspect-ratio` main size (min/max-height
    /// against the container's own containing block, `savedPercentBase`).
    @inline(never)
    func flexColumnRatioMainSize(_ s: FlexLayoutState, style: ResolvedStyle) -> CGFloat? {
        guard style.aspectRatio != nil else { return nil }
        let savedBase = percentHeightBase
        percentHeightBase = s.savedPercentBase
        defer { percentHeightBase = savedBase }
        return aspectRatioDefiniteHeight(style: style, box: s.box, contentWidth: s.contentWidth, forPercentages: false)
    }

    /// The main size (item's box-sizing convention) of a laid-out column item.
    @inline(never)
    private func flexColumnMainFromLayout(_ child: HNode, size: CGSize) -> CGFloat {
        let st = styleMap[child.id]?.style ?? ResolvedStyle()
        var main = max(0, size.height - st.margin.top - st.margin.bottom)
        if st.boxSizing == .contentBox { main = max(0, main - flexMainEdges(st, isRow: false)) }
        return main
    }

    /// §4: an anonymous flex item wraps its run of text in a block of its own, so the collapsible white space at both
    /// ends of the run goes away. Its max-content width is that of the trimmed text, as `layoutTextNode` lays it out.
    func flexTextItemMaxContentWidth(_ child: HNode) -> CGFloat {
        guard let text = child.textContent else { return 0 }
        let parentBoxed = child.parent.flatMap { styleMap[$0.id] }
        let ws = parentBoxed?.style.whiteSpace ?? .normal
        let tt = parentBoxed?.style.textTransform ?? .none
        let trimmed = applyTextTransform(normalizeStandaloneWhitespace(text, whiteSpace: ws), transform: tt)
        guard !trimmed.isEmpty else { return 0 }
        return textMeasurer.maxContentWidth(trimmed, boxedStyle: parentBoxed)
    }

    /// §9.4 step 11: a stretched item's outer cross size `outer`, with its
    /// border box clamped by the item's min/max cross size.
    func flexClampStretchedCross(_ item: FlexItemInfo, outer: CGFloat, isRow: Bool,
                                 contentWidth: CGFloat) -> CGFloat {
        let st = item.style
        let margins = isRow ? st.margin.top + st.margin.bottom : st.margin.left + st.margin.right
        let edges = flexMainEdges(st, isRow: !isRow)
        let adjust: CGFloat = st.boxSizing == .contentBox ? edges : 0
        let minC = isRow ? resolveMinHeightAgainstCB(style: st) : resolveMinWidth(style: st, availableWidth: contentWidth)
        let maxC = isRow ? resolveMaxHeightAgainstCB(style: st) : resolveMaxWidth(style: st, availableWidth: contentWidth)
        let lo = minC > 0 ? minC + adjust : 0
        let hi = maxC < CGFloat.greatestFiniteMagnitude ? maxC + adjust : CGFloat.greatestFiniteMagnitude
        let borderBox = clampDimension(outer - margins, min: lo, max: hi)
        return borderBox + margins
    }

    /// Padding + border of an item in the main axis.
    func flexMainEdges(_ st: ResolvedStyle, isRow: Bool) -> CGFloat {
        if isRow {
            let bL = st.border.leftWidth ?? st.border.width
            let bR = st.border.rightWidth ?? st.border.width
            return st.padding.left + st.padding.right + bL + bR
        }
        let bT = st.border.topWidth ?? st.border.width
        let bB = st.border.bottomWidth ?? st.border.width
        return st.padding.top + st.padding.bottom + bT + bB
    }

    /// A replaced element's natural ratio, or `aspect-ratio` (width / height).
    func flexPreferredAspectRatio(_ child: HNode, style st: ResolvedStyle) -> CGFloat? {
        guard child.nodeType == .element else { return nil }
        // the one replaced model (Sizing 4 §5.1).
        if usesReplacedSizing(child) {
            return replacedPreferredRatio(child, style: st, natural: replacedNaturalSize(child))?.ratio
        }
        if let tag = child.tagName, Self.replacedElements.contains(tag) {
            if let r = replacedIntrinsicRatio(child, style: st), r > 0 { return r }
            return nil
        }
        if let ar = st.aspectRatio, ar > 0 { return ar }
        return nil
    }

    /// The item's definite *inner* cross size: its specified cross size, or —
    /// unless `specifiedOnly` — the size stretch gives it in a single-line
    /// container with a definite cross size (§9.8 item 1). nil when neither.
    func flexDefiniteInnerCrossSize(_ child: HNode, style st: ResolvedStyle, container: ResolvedStyle,
                                    s: FlexLayoutState, specifiedOnly: Bool) -> CGFloat? {
        let crossEdges = flexMainEdges(st, isRow: !s.isRow)
        let borderBox = st.boxSizing == .borderBox
        if s.isRow {
            if let h = resolveHeightAgainstCB(style: st) {
                let inner = borderBox ? max(0, h - crossEdges) : h
                return clampDimension(inner, min: resolveMinHeightAgainstCB(style: st),
                                      max: resolveMaxHeightAgainstCB(style: st))
            }
        } else if let w = resolveWidth(style: st, availableWidth: s.contentWidth) {
            return borderBox ? max(0, w - crossEdges) : w
        }
        guard !specifiedOnly, !s.wraps,
              flexEffectiveAlign(st, container: container) == .stretch else { return nil }
        let (startAuto, endAuto) = crossAxisAutoMargins(child, isRow: s.isRow)
        guard !startAuto, !endAuto else { return nil }
        let containerCross: CGFloat
        let margins: CGFloat
        if s.isRow {
            guard let h = s.definiteContainerHeight else { return nil }
            containerCross = h
            margins = st.margin.top + st.margin.bottom
        } else {
            containerCross = s.contentWidth
            margins = st.margin.left + st.margin.right
        }
        return max(0, containerCross - margins - crossEdges)
    }

    /// An inner cross size carried through the ratio into the main axis, in the
    /// item's main-size convention (content box for `box-sizing: content-box`).
    func flexTransferredMainSize(_ innerCross: CGFloat, ratio: CGFloat, style st: ResolvedStyle,
                                 isRow: Bool) -> CGFloat {
        let inner = isRow ? innerCross * ratio : innerCross / ratio
        return st.boxSizing == .borderBox ? inner + flexMainEdges(st, isRow: isRow) : inner
    }

    /// Flexbox 1 §4.5: the automatic minimum size of an item whose min main size is `auto`, in the item's main-size
    /// convention. A scroll container has none. Otherwise the content size suggestion (min-content size, or for a
    /// replaced item with a definite cross size that size through the ratio), capped by the specified size suggestion
    /// if there is one, else by the transferred size suggestion of a replaced item; all of it clamped by the max main
    /// size. It no longer depends on the flex base size (a `flex-basis: 0` item used to get 0).
    func flexAutomaticMinimumSize(_ child: HNode, style st: ResolvedStyle, container: ResolvedStyle,
                                  s: FlexLayoutState, ratio: CGFloat?, maxMain: CGFloat,
                                  contentMain: CGFloat?) -> CGFloat {
        let isRow = s.isRow
        let isElement = child.nodeType == .element
        func scrolls(_ o: CSSOverflow) -> Bool { o == .hidden || o == .scroll || o == .auto }
        if isElement, scrolls(st.overflowX ?? st.overflow) || scrolls(st.overflowY ?? st.overflow) { return 0 }
        let isReplaced = child.tagName.map { Self.replacedElements.contains($0) } ?? false

        // Content size suggestion. A replaced item's min-content main size goes through its
        // ratio from a definite cross size, the stretched one included (§9.8 item 1: an
        // `<img>` stretched to a 30 px row is 30 x ratio wide, not its natural 180; WebKit).
        var content: CGFloat
        if isReplaced, let ratio,
           let cross = flexDefiniteInnerCrossSize(child, style: st, container: container, s: s,
                                                  specifiedOnly: Self.flexColumnLineLegacy) {
            content = flexTransferredMainSize(cross, ratio: ratio, style: st, isRow: isRow)
        } else if isRow {
            content = measureMinContentWidth(child, style: st, depth: s.depth + 1,
                                             ignoringSpecifiedWidth: true)
            if st.boxSizing == .contentBox { content = max(0, content - flexMainEdges(st, isRow: true)) }
        } else {
            content = contentMain ?? flexContentMainSize(child, style: st, isRow: false,
                                                         contentWidth: s.contentWidth, depth: s.depth)
        }
        content = min(content, maxMain)

        // Specified size suggestion (an anonymous text item has none).
        guard isElement else { return content }
        let specified: CGFloat? = isRow ? resolveWidth(style: st, availableWidth: s.contentWidth)
                                        : resolveHeightAgainstCB(style: st)
        if let specified { return min(min(specified, maxMain), content) }
        // Transferred size suggestion (replaced items with a definite cross size).
        if isReplaced, let ratio,
           let cross = flexDefiniteInnerCrossSize(child, style: st, container: container, s: s,
                                                  specifiedOnly: true) {
            return min(min(flexTransferredMainSize(cross, ratio: ratio, style: st, isRow: isRow), maxMain), content)
        }
        return content
    }

    /// CSS Flexbox §9.7: free space is computed from each item's *outer*
    /// hypothetical main size — margins included, plus padding+border for
    /// content-box items (whose hypothetical size is content-only). Leaving the
    /// margins out made a 315px row inside a 306px container look like it had
    /// +31px of free space instead of -9px, so flex-shrink never ran and buttons
    /// came out ~6% too wide (RendererReactTest's "- Decrement" never wrapped).
    func flexOuterHypotheticalMain(_ item: FlexItemInfo, isRow: Bool, contentWidth: CGFloat) -> CGFloat {
        let st = item.style
        let m = st.margin
        let marginMain = isRow ? (m.left + m.right) : (m.top + m.bottom)
        var boxExtra: CGFloat = 0
        if st.boxSizing == .contentBox {
            let ib = resolveBoxModel(style: st, availableWidth: isRow ? item.hypotheticalMainSize : contentWidth)
            boxExtra = isRow
                ? ib.paddingLeft + ib.paddingRight + ib.borderLeft + ib.borderRight
                : ib.paddingTop + ib.paddingBottom + ib.borderTop + ib.borderBottom
        }
        return item.hypotheticalMainSize + marginMain + boxExtra
    }

    // MARK: Phase 3 — flex lines (§9.3)

    func flexCollectLines(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        let items = s.items
        let isRow = s.isRow
        let contentWidth = s.contentWidth
        let mainGap = s.mainGap
        let mainAxisAvailable = s.mainAxisAvailable

        var lines: [FlexLine] = []
        if s.wraps && !items.isEmpty {
            // Wrap items into lines
            var currentLine = FlexLine(itemIndices: [], mainSize: 0)
            for i in items.indices {
                let itemMain = flexOuterHypotheticalMain(items[i], isRow: isRow, contentWidth: contentWidth)
                let gapBefore = currentLine.itemIndices.isEmpty ? 0 : mainGap
                if !currentLine.itemIndices.isEmpty && currentLine.mainSize + gapBefore + itemMain > mainAxisAvailable {
                    lines.append(currentLine)
                    currentLine = FlexLine(itemIndices: [i], mainSize: itemMain)
                } else {
                    currentLine.mainSize += gapBefore + itemMain
                    currentLine.itemIndices.append(i)
                }
            }
            if !currentLine.itemIndices.isEmpty {
                lines.append(currentLine)
            }
        } else {
            // Single line
            let totalMain = items.indices.reduce(CGFloat(0)) { acc, i in
                acc + flexOuterHypotheticalMain(items[i], isRow: isRow, contentWidth: contentWidth) + (i > 0 ? mainGap : 0)
            }
            lines.append(FlexLine(itemIndices: Array(items.indices), mainSize: totalMain))
        }
        s.lines = lines
        flexSettleIndefiniteColumnMainSize(&s)
    }

    /// §9.2 step 2 / §9.3 for an auto-height column container: its main size
    /// is the longest line's outer hypothetical size clamped by min/max-height.
    /// When a clamp applies the items flex into it (c09: max-height 40 shrinks
    /// two 24 px items to 20; a min-height still gives `justify-content` its
    /// free space); otherwise the main size stays indefinite, free space 0.
    func flexSettleIndefiniteColumnMainSize(_ s: inout FlexLayoutState) {
        guard !s.isRow, !s.mainAxisDefinite else { return }
        let lo = s.indefiniteMainMin
        let hi = s.indefiniteMainMax
        guard lo > 0 || hi < CGFloat.greatestFiniteMagnitude else { return }
        let longest = s.lines.reduce(CGFloat(0)) { max($0, $1.mainSize) }
        s.mainAxisAvailable = clampDimension(longest, min: lo, max: hi)
        s.mainAxisDefinite = true
    }

    // MARK: Phase 4 — resolve flexible lengths (§9.7)

    /// Flexbox 1 §9.7, per line, literally: pick grow or shrink from the outer hypothetical sizes; freeze the
    /// inflexible items; take the initial free space from the frozen items' target sizes and the others' *flex base
    /// sizes*; then loop — remaining free space (only `sum` of it when the unfrozen factors sum to less than 1),
    /// distribute by factor (shrink: by factor x base size), clamp to min/max (content box floored at 0), freeze the
    /// min or max violators (or everyone when the violations cancel), repeat.
    func flexResolveFlexibleLengths(_ s: inout FlexLayoutState) {
        let items = s.items
        let isRow = s.isRow
        let contentWidth = s.contentWidth
        let mainGap = s.mainGap

        for lineIdx in s.lines.indices {
            let indices = s.lines[lineIdx].itemIndices
            // Indefinite main size => the container is sized to content, so there is
            // no free space for flex-grow/flex-shrink to distribute.
            guard s.mainAxisDefinite, !indices.isEmpty else {
                for i in indices { items[i].mainSize = items[i].hypotheticalMainSize }
                continue
            }
            let available = s.mainAxisAvailable
            let gaps = mainGap * CGFloat(indices.count - 1)
            // Margins + (content-box) padding and border: outer minus inner.
            var extra: [Int: CGFloat] = [:]
            var sumHypothetical = gaps
            for i in indices {
                let outer = flexOuterHypotheticalMain(items[i], isRow: isRow, contentWidth: contentWidth)
                extra[i] = outer - items[i].hypotheticalMainSize
                sumHypothetical += outer
            }
            // Step 1: the used flex factor.
            let growing = sumHypothetical < available
            func factor(_ i: Int) -> CGFloat {
                growing ? items[i].style.flexGrow : items[i].style.flexShrink
            }
            // Step 2: size inflexible items.
            for i in indices {
                let item = items[i]
                item.mainSize = item.hypotheticalMainSize
                item.frozen = factor(i) == 0
                    || (growing && item.flexBaseSize > item.hypotheticalMainSize)
                    || (!growing && item.flexBaseSize < item.hypotheticalMainSize)
            }
            // Step 3: initial free space.
            func freeSpace() -> CGFloat {
                var used = gaps
                for i in indices {
                    used += (items[i].frozen ? items[i].mainSize : items[i].flexBaseSize) + (extra[i] ?? 0)
                }
                return available - used
            }
            let initialFree = freeSpace()
            // Step 4: loop.
            var guardCount = 0
            while guardCount <= indices.count {
                guardCount += 1
                let unfrozen = indices.filter { !items[$0].frozen }
                if unfrozen.isEmpty { break }
                var remaining = freeSpace()
                let sumFactors = unfrozen.reduce(CGFloat(0)) { $0 + factor($1) }
                if sumFactors < 1 {
                    let scaled = initialFree * sumFactors
                    if abs(scaled) < abs(remaining) { remaining = scaled }
                }
                if remaining.isFinite, remaining != 0, sumFactors > 0 {
                    if growing {
                        for i in unfrozen {
                            items[i].mainSize = items[i].flexBaseSize + remaining * (factor(i) / sumFactors)
                        }
                    } else {
                        let sumScaled = unfrozen.reduce(CGFloat(0)) {
                            $0 + items[$1].style.flexShrink * items[$1].flexBaseSize
                        }
                        for i in unfrozen {
                            let scaled = items[i].style.flexShrink * items[i].flexBaseSize
                            items[i].mainSize = sumScaled > 0
                                ? items[i].flexBaseSize - abs(remaining) * (scaled / sumScaled)
                                : items[i].flexBaseSize
                        }
                    }
                } else {
                    for i in unfrozen { items[i].mainSize = items[i].flexBaseSize }
                }
                // Fix min/max violations.
                var totalViolation: CGFloat = 0
                var violation: [Int: CGFloat] = [:]
                for i in unfrozen {
                    let item = items[i]
                    let floor = item.style.boxSizing == .borderBox ? flexMainEdges(item.style, isRow: isRow) : 0
                    let clamped = max(clampDimension(item.mainSize, min: item.minMainSize, max: item.maxMainSize), floor)
                    violation[i] = clamped - item.mainSize
                    totalViolation += clamped - item.mainSize
                    item.mainSize = clamped
                }
                // Freeze over-flexed items.
                if abs(totalViolation) < 0.001 {
                    for i in unfrozen { items[i].frozen = true }
                } else {
                    for i in unfrozen {
                        let v = violation[i] ?? 0
                        if (totalViolation > 0 && v > 0) || (totalViolation < 0 && v < 0) { items[i].frozen = true }
                    }
                }
            }
        }
    }

    // MARK: Phase 5 — cross sizes (§9.4 steps 7-8)

    func flexDetermineCrossSizes(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        let items = s.items
        let isRow = s.isRow
        let contentWidth = s.contentWidth
        let depth = s.depth

        // Lay out children and compute cross sizes
        for lineIdx in s.lines.indices {
            var maxCross: CGFloat = 0
            for i in s.lines[lineIdx].itemIndices {
                let item = items[i]
                let childAvailableWidth: CGFloat
                if isRow {
                    // mainSize coordinate system depends on box-sizing:
                    //   content-box: content only (phase 9 adds padding+border as mainBoxExtra)
                    //   border-box: content+padding+border
                    // layoutNode expects availableWidth to include margin+padding+border
                    // (it subtracts them internally via resolveBoxModel).
                    let itemMargins = item.style.margin.left + item.style.margin.right
                    let itemEdge: CGFloat
                    if item.style.boxSizing == .contentBox {
                        let bL = item.style.border.leftWidth ?? item.style.border.width
                        let bR = item.style.border.rightWidth ?? item.style.border.width
                        itemEdge = item.style.padding.left + item.style.padding.right + bL + bR
                    } else {
                        itemEdge = 0
                    }
                    childAvailableWidth = item.mainSize + itemEdge + itemMargins
                } else {
                    // Column flex: non-stretched items use intrinsic (shrink-to-fit) width
                    childAvailableWidth = flexColumnItemLayoutWidth(item.node, style: item.style, container: style,
                                                                    contentWidth: contentWidth, depth: depth)
                }
                let childSize: CGSize
                if !isRow, s.definiteColumnHeight == nil, let laid = item.contentLayout,
                   laid.availableWidth == childAvailableWidth {
                    // Laid out at this width for its flex base size; an indefinite column gives it no other constraint,
                    // so that layout stands.
                    childSize = laid.size
                } else {
                    childSize = flexLayoutItemForCrossSize(item, availableWidth: childAvailableWidth,
                                                           s: s, depth: depth)
                }
                item.crossSize = isRow ? childSize.height : childSize.width
                item.baseline = firstBaselineOffset(item.node, style: item.style)
                let cross = isRow ? childSize.height : childSize.width
                if cross > maxCross { maxCross = cross }
            }
            s.lines[lineIdx].crossSize = maxCross
        }
    }

    /// Phase 5's layout of one item at its used main size. §9.8 item 2: in a column container with a definite height
    /// the item's post-flexing main size is definite, so its content — percentage heights, a nested container's
    /// alignment — is laid out against it. The item's `height` is set to the main size for this one layout and restored
    /// (a row item gets its main size as the available width already).
    @inline(never)
    func flexLayoutItemForCrossSize(_ item: FlexItemInfo, availableWidth: CGFloat,
                                    s: FlexLayoutState, depth: Int) -> CGSize {
        // §9.7 / §9.4 step 7: a row item is laid out at its *used* main size. A declared `width` would otherwise win
        // inside the block layout — a percentage re-resolved against the item's own available width (`width: 50%` → 25
        // %), a grown or shrunk length ignored — and its content wrapped at the wrong width. `mainSize` is in the
        // item's own box-sizing convention, like `width`. The same holds for `min-width`/`max-width` (a search site's
        // search bar: `max-width: calc(100% - 54px)` on a nested flex container re-resolved against its own 314 px gave
        // 260 to its items): `flexPinUsedWidth`.
        if s.isRow, item.node.nodeType == .element, let pin = flexPinUsedWidth(item) {
            let size = layoutNode(item.node, availableWidth: availableWidth,
                                  parentContentOrigin: .zero, depth: depth + 1)
            flexUnpinUsedWidth(pin)
            return size
        }
        let columnPin = s.isRow ? nil : flexPinColumnWidth(item.node, marginBoxWidth: availableWidth, contentWidth: s.contentWidth)
        defer { if let columnPin { flexUnpinUsedWidth(columnPin) } }
        guard !s.isRow, s.definiteColumnHeight != nil, item.node.nodeType == .element,
              let boxed = styleMap[item.node.id],
              boxed.style.height == nil, boxed.style.heightPercent == nil,
              boxed.style.heightCalcExpr == nil, boxed.style.heightSizing == nil
        else {
            return layoutNode(item.node, availableWidth: availableWidth,
                              parentContentOrigin: .zero, // temporary, repositioned in phase 9
                              depth: depth + 1)
        }
        boxed.style.height = item.mainSize
        let size = layoutNode(item.node, availableWidth: availableWidth,
                              parentContentOrigin: .zero, depth: depth + 1)
        boxed.style.height = nil
        return size
    }

    // MARK: Phase 8 — container cross size, `align-content`, line positions (§9.4 steps 15-16)

    func flexAlignContent(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        let box = s.box
        let crossGap = s.crossGap
        var crossCursor: CGFloat = 0

        // §9.4 step 8: a line holding baseline-aligned items is at least max ascent + max descent tall.
        if s.isRow { flexLineBaselineGroups(&s, style: style) }

        // Per CSS spec (align-content: stretch default), a single flex line
        // stretches to fill the container's cross-axis dimension. This allows
        // align-items: center to center items within the full container width/height.
        let containerCrossSize: CGFloat
        if s.isRow {
            let vertEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
            // The container's own height and min-height resolve against *its* containing block, which phase 2 recorded
            // before switching `percentHeightBase` to the container's content height.
            if let definiteH = s.definiteContainerHeight {
                containerCrossSize = definiteH
            } else {
                let adjustedMinH = s.containerMinContentHeight
                // For multi-line flex, use sum of all line cross sizes, not just first line
                let totalLineCrossFallback = s.lines.reduce(CGFloat(0)) { $0 + $1.crossSize }
                    + crossGap * CGFloat(max(0, s.lines.count - 1))
                let fallback = adjustedMinH > 0 ? adjustedMinH : totalLineCrossFallback
                // §9.8.1: a row container stretched by its parent has that
                // definite cross size (the parent keeps its frame at it).
                containerCrossSize = s.crossOverride ?? fallback
            }
        } else {
            containerCrossSize = s.contentWidth
        }
        s.containerCrossSize = containerCrossSize
        // §9.4 step 8: only a *single-line* (`nowrap`) container's line takes its inner cross size; a multi-line
        // container with one line leaves that to `align-content`. When that cross size is definite (a row container's
        // `height`, or the stretch of its parent) the line is *exactly* that size, also when its items are taller —
        // they overflow (§9.4 step 8 "If the flex container is single-line and has a definite cross size, the cross
        // size of the flex line is the flex container's inner cross size"; a search site's search bar: `height: 48px`,
        // a button whose line box is 51 → every item 48). A column container's inner width is always known by now (its
        // own width, or the shrink-to-fit width it was given), so its single line is exactly that wide too: a wider
        // item (an `<img>` at its natural 180 px in a 52 px column) is stretched or overflows by its alignment, never
        // widens the line (a social site's "from the owner" logo; WebKit
        // `RenderFlexibleBox::computeCrossSizeForFlexLine`).
        if !s.wraps, s.lines.count == 1 {
            if s.isRow ? (s.definiteContainerHeight != nil || s.crossOverride != nil) : !Self.flexColumnLineLegacy {
                s.lines[0].crossSize = containerCrossSize
            } else if s.lines[0].crossSize < containerCrossSize {
                s.lines[0].crossSize = containerCrossSize
            }
        }

        // align-content: distribute cross-axis space among flex lines.
        // Per CSS spec, align-content applies to any multi-line flex container
        // (flex-wrap != nowrap), even if there's only one line of items.
        var alignContentLineSpacing: CGFloat = 0
        if s.wraps {
            let totalLineCross = s.lines.reduce(CGFloat(0)) { $0 + $1.crossSize }
            let totalCrossGaps = crossGap * CGFloat(max(0, s.lines.count - 1))
            // CSS Flexbox §8.4: only `stretch` treats negative free space as
            // zero. The positional values genuinely overflow the start edge —
            // `.t49-c`'s four wrapped lines need 40 px in a 28 px box, and
            // `align-content: flex-end` moves them 12 px *above* the content edge
            // (WebKit y 168, ours 180).
            let rawFreeCrossSpace = containerCrossSize - totalLineCross - totalCrossGaps
            // Align 3 §6.1: `start`/`end` follow the writing mode — under `wrap-reverse` cross-start is its end. The
            // positions are from cross-start; phase 9 mirrors `wrap-reverse` around the container, so `flex-start`
            // packs at the bottom.
            let crossReversed = style.flexWrap == .wrapReverse
            let alignContent: CSSAlignContent
            switch style.alignContent {
            case .start: alignContent = crossReversed ? .flexEnd : .flexStart
            case .end: alignContent = crossReversed ? .flexStart : .flexEnd
            default: alignContent = style.alignContent
            }
            let freeCrossSpace = (alignContent == .stretch
                                  || alignContent == .spaceBetween
                                  || alignContent == .spaceAround
                                  || alignContent == .spaceEvenly)
                ? max(0, rawFreeCrossSpace)
                : rawFreeCrossSpace

            switch alignContent {
            case .flexStart, .start, .end:   // start/end were mapped above
                break
            case .stretch:
                // Distribute remaining cross-space equally among lines
                if freeCrossSpace > 0, !s.lines.isEmpty {
                    let extra = freeCrossSpace / CGFloat(s.lines.count)
                    for i in s.lines.indices {
                        s.lines[i].crossSize += extra
                    }
                }
            case .flexEnd:
                crossCursor = freeCrossSpace
            case .center:
                crossCursor = freeCrossSpace / 2
            case .spaceBetween:
                alignContentLineSpacing = s.lines.count > 1 ? freeCrossSpace / CGFloat(s.lines.count - 1) : 0
            case .spaceAround:
                let space = s.lines.count > 0 ? freeCrossSpace / CGFloat(s.lines.count) : 0
                crossCursor = space / 2
                alignContentLineSpacing = space
            case .spaceEvenly:
                let space = s.lines.count > 0 ? freeCrossSpace / CGFloat(s.lines.count + 1) : 0
                crossCursor = space
                alignContentLineSpacing = space
            }
        }
        s.alignContentLineSpacing = alignContentLineSpacing

        // Line positions: each line starts where the previous one ended plus the
        // cross gap and the `align-content` spacing.
        for lineIdx in s.lines.indices {
            s.lines[lineIdx].crossStart = crossCursor
            crossCursor += s.lines[lineIdx].crossSize + crossGap + alignContentLineSpacing
        }
        s.crossCursor = crossCursor
    }

    // MARK: Axes (Flexbox 1 §5.1, §5.2; Writing Modes 3 §2.1)

    /// How the flex axes lie in the content box. Phases 6-8 measure from main-start / cross-start; phase 9 turns that
    /// into physical coordinates. `mainMirrored` / `crossMirrored`: that start is the right (x) or bottom (y) edge —
    /// `row-reverse` and `rtl` flip a row's main axis (both: back to the left), `column-reverse` a column's,
    /// `wrap-reverse` the cross axis, and `rtl` a column's cross axis (its inline axis). `mainReversed` /
    /// `crossReversed`: main-/cross-start is the writing mode's *end* in that axis, which is what separates `start` /
    /// `end` from `flex-start` / `flex-end` (Box Alignment 3 §6.1).
    struct FlexAxes {
        let isRow: Bool
        let mainMirrored: Bool
        let crossMirrored: Bool
        let mainReversed: Bool
        let crossReversed: Bool
    }

    func flexAxes(_ style: ResolvedStyle, isRow: Bool) -> FlexAxes {
        let rtl = style.direction == .rtl
        let wrapReverse = style.flexWrap == .wrapReverse
        if isRow {
            let reverse = style.flexDirection == .rowReverse
            return FlexAxes(isRow: true, mainMirrored: reverse != rtl, crossMirrored: wrapReverse,
                            mainReversed: reverse, crossReversed: wrapReverse)
        }
        let reverse = style.flexDirection == .columnReverse
        return FlexAxes(isRow: false, mainMirrored: reverse, crossMirrored: rtl != wrapReverse,
                        mainReversed: reverse, crossReversed: wrapReverse)
    }

    /// The container's used content height: its definite height, else the lines' cross extent (row) or the longest line
    /// (column), clamped by `min-height` / `max-height`. Resolved against the container's own containing block
    /// (`savedPercentBase`) whatever `percentHeightBase` holds during phase 6 needs it for a column's free space, phase
    /// 9 to mirror, `flexFinishContainer` sizes the box with it.
    @inline(never)
    func flexUsedContentHeight(_ s: FlexLayoutState, style: ResolvedStyle) -> CGFloat {
        let box = s.box
        let verticalEdge = box.borderTop + box.paddingTop + box.paddingBottom + box.borderBottom
        let savedBase = percentHeightBase
        percentHeightBase = s.savedPercentBase
        defer { percentHeightBase = savedBase }
        // Remove the trailing gap + `align-content` spacing after the last line.
        let trailing = s.lines.isEmpty ? 0 : (s.crossGap + s.alignContentLineSpacing)
        let contentHeight: CGFloat
        if let explicitH = resolveHeightAgainstCB(style: style) {
            contentHeight = style.boxSizing == .borderBox ? max(0, explicitH - verticalEdge) : explicitH
        } else if !s.isRow, let stretched = s.crossOverride {
            contentHeight = stretched   // §9.8.1: the stretched size (phase 2)
        } else if let ar = style.aspectRatio, ar > 0 {
            // A column's content extent is its main extent; `crossCursor` is its width
            // (a 120-wide 4/3 column measured 120 tall, WebKit 90).
            let extent = s.isRow || Self.aspectPercentBaseLegacy ? s.crossCursor - trailing : s.maxMainExtent
            contentHeight = max(extent, Self.aspectPercentBaseLegacy ? s.contentWidth / ar
                                : aspectRatioContentHeight(style: style, box: box, contentWidth: s.contentWidth))
        } else if s.isRow {
            contentHeight = s.crossCursor - trailing
        } else {
            // Column flex: height = max main-axis extent across all lines
            contentHeight = s.maxMainExtent
        }
        // Clamp by min/max height (convert from border-box to content-box when needed)
        var minH = resolveMinHeightAgainstCB(style: style)
        var maxH = resolveMaxHeightAgainstCB(style: style)
        if style.boxSizing == .borderBox {
            if minH > 0 { minH = max(0, minH - verticalEdge) }
            if maxH < CGFloat.greatestFiniteMagnitude { maxH = max(0, maxH - verticalEdge) }
        }
        return clampDimension(contentHeight, min: minH, max: maxH)
    }

    // MARK: Phase 6 — main-axis alignment (§9.5 steps 12-13, §8.1-8.2)

    func flexAlignMainAxis(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        flexMeasureMainExtent(&s, style: style)
        // The inner main size every line is aligned in. A column container of
        // auto height is as tall as its longest line (so no free space) unless
        // `min-height` / `max-height` says otherwise.
        let innerMain = s.isRow ? s.contentWidth : s.usedContentHeight
        let axes = flexAxes(style, isRow: s.isRow)
        for lineIdx in s.lines.indices {
            flexJustifyLine(s.items, s.lines[lineIdx].itemIndices, innerMain: innerMain, axes: axes,
                            justify: style.justifyContent, contentWidth: s.contentWidth, mainGap: s.mainGap)
        }
    }

    /// The longest line's outer main size (`auto` margins as 0, gaps
    /// included) — it sizes a column container whose height is auto — and
    /// the container's used content height.
    @inline(never)
    func flexMeasureMainExtent(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        var maxMainExtent: CGFloat = 0
        for line in s.lines {
            let used = flexLineOuterMain(s.items, line.itemIndices, isRow: s.isRow,
                                         contentWidth: s.contentWidth, mainGap: s.mainGap)
            if used > maxMainExtent { maxMainExtent = used }
        }
        s.maxMainExtent = maxMainExtent
        s.usedContentHeight = flexUsedContentHeight(s, style: style)
    }

    /// A line's outer main size: its items' outer sizes plus the gaps.
    @inline(never)
    func flexLineOuterMain(_ items: [FlexItemInfo], _ indices: [Int], isRow: Bool,
                           contentWidth: CGFloat, mainGap: CGFloat) -> CGFloat {
        var used: CGFloat = 0
        for (k, i) in indices.enumerated() {
            used += flexOuterMainSize(items[i], isRow: isRow, contentWidth: contentWidth) + (k > 0 ? mainGap : 0)
        }
        return used
    }

    /// §9.5 steps 12-13 for one line: `mainPosition` (margin-box start from
    /// main-start) and the used main-axis margins of each item.
    @inline(never)
    func flexJustifyLine(_ items: [FlexItemInfo], _ indices: [Int], innerMain: CGFloat, axes: FlexAxes,
                         justify: CSSJustifyContent, contentWidth: CGFloat, mainGap: CGFloat) {
        let isRow = axes.isRow
        var free = innerMain - flexLineOuterMain(items, indices, isRow: isRow,
                                                 contentWidth: contentWidth, mainGap: mainGap)
        if !free.isFinite { free = 0 }
        // §9.5 step 12: positive free space goes to the main-axis `auto`
        // margins first, equally; otherwise they are 0 (07-9).
        var autoCount = 0
        for i in indices {
            let (a, b) = flexMainAxisAutoMargins(items[i].node, isRow: isRow)
            autoCount += (a ? 1 : 0) + (b ? 1 : 0)
        }
        let autoShare: CGFloat = autoCount > 0 && free > 0 ? free / CGFloat(autoCount) : 0
        if autoCount > 0 && free > 0 { free = 0 }
        // §9.5 step 13: `justify-content` with what is left. Negative free
        // space is not clamped: `center` / `flex-end` overflow the start edge
        // (§8.2, Align 3 default `unsafe`; 07-10).
        let (lead, between) = flexJustifyOffsets(justify, free: free, count: indices.count, axes: axes)
        var mainCursor = lead
        for (localIdx, i) in indices.enumerated() {
            if localIdx > 0 {
                mainCursor += mainGap + between
            }
            let item = items[i]
            item.mainPosition = mainCursor
            item.usedMargin = flexUsedMainMargins(item, isRow: isRow, autoShare: autoShare)
            // Advance main cursor by item size + its used margins along main axis
            let mainBoxExtra = flexBoxExtras(item, isRow: isRow, contentWidth: contentWidth).main
            mainCursor += item.mainSize + mainBoxExtra
                + (isRow ? item.usedMargin.left + item.usedMargin.right : item.usedMargin.top + item.usedMargin.bottom)
        }
    }

    /// An item's outer main size with `auto` margins as 0 (their px field).
    func flexOuterMainSize(_ item: FlexItemInfo, isRow: Bool, contentWidth: CGFloat) -> CGFloat {
        let m = item.style.margin
        let marginMain = isRow ? m.left + m.right : m.top + m.bottom
        return marginMain + item.mainSize + flexBoxExtras(item, isRow: isRow, contentWidth: contentWidth).main
    }

    /// (start, end) main-axis margins that are `auto`, physical (left/right,
    /// top/bottom). Out of line, read through the boxed style.
    @inline(never)
    func flexMainAxisAutoMargins(_ node: HNode, isRow: Bool) -> (Bool, Bool) {
        guard let boxed = styleMap[node.id] else { return (false, false) }
        return isRow ? (boxed.style.marginAutoLeft, boxed.style.marginAutoRight)
                     : (boxed.style.marginAutoTop, boxed.style.marginAutoBottom)
    }

    /// The item's margins with each main-axis `auto` one given `autoShare`.
    @inline(never)
    func flexUsedMainMargins(_ item: FlexItemInfo, isRow: Bool, autoShare: CGFloat) -> CSSEdgeInsets {
        var m = item.style.margin
        let (a, b) = flexMainAxisAutoMargins(item.node, isRow: isRow)
        if isRow {
            if a { m.left = autoShare }
            if b { m.right = autoShare }
        } else {
            if a { m.top = autoShare }
            if b { m.bottom = autoShare }
        }
        return m
    }

    /// Box Alignment 3 §5.1 / Flexbox 1 §8.2 for one line: the first item's offset from main-start and the extra space
    /// between items (on top of the gap). `free` may be negative: the positional values then overflow, `space-between`
    /// falls back to `flex-start`, `space-around` / `space-evenly` to (safe) start as in WebKit (j11). `start`/`end`
    /// follow the writing mode, `left`/`right` are physical and act as `start` in a column (§6.1; 07-12).
    func flexJustifyOffsets(_ j: CSSJustifyContent, free: CGFloat, count: Int,
                            axes: FlexAxes) -> (lead: CGFloat, between: CGFloat) {
        let n = CGFloat(max(1, count))
        switch j {
        case .flexStart: return (0, 0)
        case .flexEnd: return (free, 0)
        case .center: return (free / 2, 0)
        case .start: return (axes.mainReversed ? free : 0, 0)
        case .end: return (axes.mainReversed ? 0 : free, 0)
        case .left, .right:
            guard axes.isRow else { return (axes.mainReversed ? free : 0, 0) }
            let atMainStart = (j == .left) != axes.mainMirrored
            return (atMainStart ? 0 : free, 0)
        case .spaceBetween:
            return (0, free > 0 && count > 1 ? free / (n - 1) : 0)
        case .spaceAround:
            guard free > 0 else { return (0, 0) }
            return (free / n / 2, free / n)
        case .spaceEvenly:
            guard free > 0 else { return (0, 0) }
            return (free / (n + 1), free / (n + 1))
        }
    }

    /// Padding + border in the main and cross axes for a content-box item
    /// (whose main size is content-only); zero for border-box items, whose main
    /// size already is the border box.
    func flexBoxExtras(_ item: FlexItemInfo, isRow: Bool, contentWidth: CGFloat) -> (main: CGFloat, cross: CGFloat) {
        guard item.style.boxSizing == .contentBox else { return (0, 0) }
        let itemBox = resolveBoxModel(style: item.style, availableWidth: isRow ? item.mainSize : contentWidth)
        let horizontal = itemBox.paddingLeft + itemBox.paddingRight + itemBox.borderLeft + itemBox.borderRight
        let vertical = itemBox.paddingTop + itemBox.paddingBottom + itemBox.borderTop + itemBox.borderBottom
        return isRow ? (horizontal, vertical) : (vertical, horizontal)
    }

    // MARK: Phase 7 — cross-axis alignment (§9.6, §8.1 cross auto margins, §8.3)

    /// The item's `align-self`, with `auto` resolved to the container's `align-items`.
    func flexEffectiveAlign(_ itemStyle: ResolvedStyle, container style: ResolvedStyle) -> CSSAlignItems {
        itemStyle.alignSelf.resolved(style.alignItems)
    }

    /// Box Alignment 3 §6.1 in flex terms: `start`/`end` and `self-start`/`self-end` as `flex-start`/`flex-end` of the
    /// line. `start`/`end` follow the container's writing mode, the `self-` pair the item's; in a row the cross axis is
    /// the block axis (`direction` does not flip it), in a column the inline axis. Baseline alignment needs a row: in a
    /// column it falls back to `self-start` / `self-end` (§9.3). Other values come back unchanged.
    func flexCrossAlign(_ align: CSSAlignItems, itemRTL: Bool, axes: FlexAxes) -> CSSAlignItems {
        var a = align
        if !axes.isRow {
            if a == .baseline { a = .selfStart } else if a == .lastBaseline { a = .selfEnd }
        }
        switch a {
        case .start: return axes.crossReversed ? .flexEnd : .flexStart
        case .end: return axes.crossReversed ? .flexStart : .flexEnd
        case .selfStart, .selfEnd:
            let startIsCrossStart = axes.isRow ? !axes.crossReversed : itemRTL == axes.crossMirrored
            return (a == .selfStart) == startIsCrossStart ? .flexStart : .flexEnd
        default:
            return a
        }
    }

    /// §9.4 step 8 / §8.3: per line of a row container, the baseline-sharing groups — items aligned `baseline` (first)
    /// or `last baseline` whose cross margins are not `auto`. The line is at least max ascent + max descent tall for
    /// each group. Phase 7 puts the first group flush with the line's cross-start edge and the last group with its
    /// cross-end edge (§8.3) — under `wrap-reverse` cross-start is the bottom, so there the largest *descent* decides
    /// (WebKit).
    @inline(never)
    func flexLineBaselineGroups(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        for lineIdx in s.lines.indices {
            var firstAscent: CGFloat = -1, firstDescent: CGFloat = -1
            var lastAscent: CGFloat = -1, lastDescent: CGFloat = -1
            for i in s.lines[lineIdx].itemIndices {
                let item = s.items[i]
                let (a, b) = crossAxisAutoMargins(item.node, isRow: true)
                if a || b { continue }
                switch flexEffectiveAlign(item.style, container: style) {
                case .baseline:
                    firstAscent = max(firstAscent, item.baseline)
                    firstDescent = max(firstDescent, max(0, item.crossSize - item.baseline))
                case .lastBaseline:
                    // Phase 5 laid the item out at the origin: its last line
                    // box's baseline from its margin-box top.
                    item.lastBaseline = atomicBaselineOffset(item.node, style: item.style,
                                                             size: CGSize(width: 0, height: item.crossSize),
                                                             availableWidth: s.contentWidth)
                    lastAscent = max(lastAscent, item.lastBaseline)
                    lastDescent = max(lastDescent, max(0, item.crossSize - item.lastBaseline))
                default:
                    continue
                }
            }
            if firstAscent >= 0 {
                s.lines[lineIdx].baselineAscent = firstAscent
                s.lines[lineIdx].baselineDescent = firstDescent
                s.lines[lineIdx].crossSize = max(s.lines[lineIdx].crossSize, firstAscent + firstDescent)
            }
            if lastAscent >= 0 {
                s.lines[lineIdx].lastBaselineAscent = lastAscent
                s.lines[lineIdx].lastBaselineDescent = lastDescent
                s.lines[lineIdx].crossSize = max(s.lines[lineIdx].crossSize, lastAscent + lastDescent)
            }
        }
    }

    func flexAlignCrossAxis(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        let items = s.items
        let isRow = s.isRow
        let contentWidth = s.contentWidth
        let axes = flexAxes(style, isRow: isRow)

        for lineIdx in s.lines.indices {
            let indices = s.lines[lineIdx].itemIndices
            let lineCross = s.lines[lineIdx].crossSize
            let line = s.lines[lineIdx]

            for i in indices {
                let item = items[i]
                let itemCrossSize = item.crossSize

                // Determine cross-axis position from align-items/align-self
                let effectiveAlign = flexEffectiveAlign(item.style, container: style)

                var crossOffset: CGFloat
                let actualCrossSize: CGFloat

                // margin:auto on cross-axis overrides align-items/align-self per CSS spec Flexbox §8.1: both cross-axis
                // margins auto centre the item, one pushes it to the other side (`margin-top: auto` alone used to
                // centre). The margins are physical, so the push is too; negative free space gives them 0 (§9.6 step
                // 14, WebKit).
                let (crossStartAuto, crossEndAuto) = crossAxisAutoMargins(item.node, isRow: isRow)
                let crossMarginAuto = crossStartAuto || crossEndAuto
                if crossMarginAuto {
                    let crossFree = max(0, lineCross - itemCrossSize)
                    let physicalStart = crossStartAuto && crossEndAuto ? crossFree / 2 : (crossStartAuto ? crossFree : 0)
                    crossOffset = axes.crossMirrored ? lineCross - itemCrossSize - physicalStart : physicalStart
                    actualCrossSize = itemCrossSize
                    flexNoteCrossAutoMargins(item, isRow: isRow, start: crossStartAuto ? physicalStart : nil,
                                             end: crossEndAuto ? crossFree - physicalStart : nil)
                } else {
                    switch flexCrossAlign(effectiveAlign, itemRTL: item.style.direction == .rtl, axes: axes) {
                    case .flexStart:
                        crossOffset = 0
                        actualCrossSize = itemCrossSize
                    case .flexEnd:
                        crossOffset = lineCross - itemCrossSize
                        actualCrossSize = itemCrossSize
                    case .center:
                        crossOffset = (lineCross - itemCrossSize) / 2
                        actualCrossSize = itemCrossSize
                    case .stretch:
                        crossOffset = 0
                        // `align-items: stretch` only stretches items whose cross size
                        // is `auto` (CSS Flexbox §9.4). An item with an explicit
                        // width (column flex) or height (row flex) keeps that size;
                        // stretching it made every child of a column flex container
                        // span the full content width.
                        let sBox = resolveBoxModel(style: item.style, availableWidth: contentWidth)
                        let sMargin = item.style.margin
                        let borderBoxCross = item.style.boxSizing == .borderBox
                        if isRow, let defH = resolveHeightAgainstCB(style: item.style) {
                            let edge = borderBoxCross ? 0 : sBox.paddingTop + sBox.paddingBottom + sBox.borderTop + sBox.borderBottom
                            actualCrossSize = defH + edge + sMargin.top + sMargin.bottom
                        } else if !isRow, let defW = resolveWidth(style: item.style, availableWidth: contentWidth) {
                            let edge = borderBoxCross ? 0 : sBox.paddingLeft + sBox.paddingRight + sBox.borderLeft + sBox.borderRight
                            actualCrossSize = defW + edge + sMargin.left + sMargin.right
                        } else {
                            // §9.4 step 11: clamped by the item's min/max cross size.
                            actualCrossSize = flexClampStretchedCross(item, outer: lineCross, isRow: isRow,
                                                                      contentWidth: contentWidth)
                        }
                    case .baseline:
                        // First baselines meet on the line's shared baseline: the gap to cross-start is the group's
                        // largest ascent (descent under `wrap-reverse`) less the item's own.
                        crossOffset = axes.crossMirrored
                            ? max(0, line.baselineDescent - (itemCrossSize - item.baseline))
                            : max(0, line.baselineAscent - item.baseline)
                        actualCrossSize = itemCrossSize
                    default:
                        // `last baseline` (Align 3 §9.1): the same from cross-end.
                        let endGap = axes.crossMirrored
                            ? max(0, line.lastBaselineAscent - item.lastBaseline)
                            : max(0, line.lastBaselineDescent - (itemCrossSize - item.lastBaseline))
                        crossOffset = lineCross - itemCrossSize - endGap
                        actualCrossSize = itemCrossSize
                    }
                }
                item.effectiveAlign = effectiveAlign
                item.crossMarginAuto = crossMarginAuto
                item.crossOffset = crossOffset
                item.actualCrossSize = actualCrossSize
            }
        }
    }

    /// Records the used cross-axis `auto` margins (physical start/end) in
    /// `usedMargin`, for the computed-style instrument.
    @inline(never)
    func flexNoteCrossAutoMargins(_ item: FlexItemInfo, isRow: Bool, start: CGFloat?, end: CGFloat?) {
        if isRow {
            if let start { item.usedMargin.top = start }
            if let end { item.usedMargin.bottom = end }
        } else {
            if let start { item.usedMargin.left = start }
            if let end { item.usedMargin.right = end }
        }
    }

    // MARK: Phase 9 — frames, stretched re-layout, relative offsets

    func flexPlaceItems(_ s: inout FlexLayoutState, style: ResolvedStyle) {
        let items = s.items
        let isRow = s.isRow
        let contentWidth = s.contentWidth
        let contentOrigin = s.contentOrigin
        let depth = s.depth
        let axes = flexAxes(style, isRow: isRow)
        // Phases 6-8 measured from main-/cross-start; a mirrored axis runs from the content box's right or bottom edge,
        // so the physical position is computed here instead of mirroring placed subtrees around the lines' extent
        // (which packed `wrap-reverse` lines at the top and ignored `rtl`).
        let innerMain = isRow ? contentWidth : s.usedContentHeight
        let innerCross = isRow ? s.usedContentHeight : contentWidth

        for lineIdx in s.lines.indices {
            let lineStart = s.lines[lineIdx].crossStart
            for i in s.lines[lineIdx].itemIndices {
                let origin = flexBorderBoxOrigin(items[i], lineStart: lineStart, axes: axes,
                                                 innerMain: innerMain, innerCross: innerCross,
                                                 contentWidth: contentWidth, contentOrigin: contentOrigin)
                flexPlaceItem(items[i], borderBoxOrigin: origin, isRow: isRow,
                              contentWidth: contentWidth, contentOrigin: contentOrigin,
                              container: s.node, depth: depth)
                FlexItemUsedMargins.record(items[i].node.id, items[i].usedMargin)
            }
        }

        // Position 3 §3.1: a relatively positioned flex item is offset after flex layout (the phase-3 offset was lost
        // to phase 4).
        applyFlexItemRelativeOffsets(items.map { $0.node }, containerWidth: contentWidth)
    }

    /// The physical origin of an item's border box: its margin box (main-axis
    /// margins as used, their `auto` shares included; cross-axis `auto`
    /// margins as 0, phase 7 put their space in `crossOffset`) plus the
    /// start-side margins — the used main-axis one, the specified cross one.
    func flexBorderBoxOrigin(_ item: FlexItemInfo, lineStart: CGFloat, axes: FlexAxes,
                             innerMain: CGFloat, innerCross: CGFloat,
                             contentWidth: CGFloat, contentOrigin: CGPoint) -> CGPoint {
        let um = item.usedMargin
        let mainBoxExtra = flexBoxExtras(item, isRow: axes.isRow, contentWidth: contentWidth).main
        let outerMain = item.mainSize + mainBoxExtra + (axes.isRow ? um.left + um.right : um.top + um.bottom)
        let main = axes.mainMirrored ? innerMain - item.mainPosition - outerMain : item.mainPosition
        let relativeCross = lineStart + item.crossOffset
        let outerCross = axes.isRow || item.actualCrossSize > 0 ? item.actualCrossSize : contentWidth
        let cross = axes.crossMirrored ? innerCross - relativeCross - outerCross : relativeCross
        let m = item.style.margin
        return axes.isRow
            ? CGPoint(x: contentOrigin.x + main + um.left, y: contentOrigin.y + cross + m.top)
            : CGPoint(x: contentOrigin.x + cross + m.left, y: contentOrigin.y + main + um.top)
    }

    /// Writes one item's final frame and re-lays it out where stretch changed
    /// its cross size, then moves its subtree to the new origin.
    nonisolated static let flexStretchDepthLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_FLEX_STRETCH_DEPTH_LEGACY"] == "1"
        if on { print("[FlexLayout] stretched item's percentage-height children laid out at the item's depth (HYDRADOM_FLEX_STRETCH_DEPTH_LEGACY=1)") }
        return on
    }()

    func flexPlaceItem(_ item: FlexItemInfo, borderBoxOrigin: CGPoint, isRow: Bool,
                       contentWidth: CGFloat, contentOrigin: CGPoint,
                       container node: HNode, depth: Int) {
        let itemMainSize = item.mainSize
        let itemCrossSize = item.crossSize
        let actualCrossSize = item.actualCrossSize

        // Phase 9 computed the physical border-box origin (`flexBorderBoxOrigin`).
        let itemMargin = item.style.margin
        let x: CGFloat
        let y: CGFloat
        let w: CGFloat
        let h: CGFloat

        // For content-box items, itemMainSize is content-only width —
        // the frame needs padding+border added to be the border-box size.
        // For border-box items, itemMainSize already IS the border-box.
        let mainBoxExtra = flexBoxExtras(item, isRow: isRow, contentWidth: contentWidth).main

        if isRow {
            x = borderBoxOrigin.x
            y = borderBoxOrigin.y
            w = itemMainSize + mainBoxExtra
            h = max(0, actualCrossSize - itemMargin.top - itemMargin.bottom)
        } else {
            x = borderBoxOrigin.x
            y = borderBoxOrigin.y
            // §9.4 step 11: the used cross size is phase 7's, also when it is 0 — an empty item that is not stretched
            // is fit-content, i.e. 0 wide (WebKit u2p 0x0); 0 used to fall back to the container's content width.
            w = max(0, actualCrossSize - itemMargin.left - itemMargin.right)
            h = itemMainSize + mainBoxExtra
        }

        // Update the child's stored rect to its final position
        let childFrame = CGRect(x: x, y: y, width: w, height: h)
        if Self.rnLayoutDebug { print("[LD] flexPlace parent=\(dbgName(node)) item=\(dbgName(item.node)) frame=\(childFrame) contentOrigin=\(contentOrigin) depth=\(depth)") }
        let phase5Frame = results[item.node.id]
        results[item.node.id] = childFrame

        // For stretched items, the cross-axis size changed from intrinsic
        // to lineCross. Re-layout children at the new stretched size so
        // vertically-centered children within stretched items are positioned correctly.
        //
        // When that re-layout runs the item's **own** container algorithm it hands it `childFrame.origin` — i.e. the
        // item's final, absolute position — so everything under the item comes back already placed.
        // `relayoutChildrenWithNewOrigin` below assumes the opposite (phase 5 laid the subtree out at (0, 0)) and would
        // add the item's origin a second time: a product site's `.tile-content` (a column flexbox that is itself a
        // stretched item of `.tile-wrapper`) put its `.tile-copy-wrapper` at exactly 2x its own origin, which is what
        // pushed the gift-card hero's `.tile-ctas` to y = 8441 against WebKit's 4257.
        var itemPlacedAtFinalOrigin = false
        if item.effectiveAlign == .stretch && !item.crossMarginAuto && abs(actualCrossSize - itemCrossSize) > 0.5 {
            // Full re-layout with the stretched frame dimensions
            let stretchedBox = resolveBoxModel(style: item.style, availableWidth: isRow ? w : contentWidth)
            let stretchedContentOrigin = CGPoint(
                x: childFrame.origin.x + stretchedBox.borderLeft + stretchedBox.paddingLeft,
                y: childFrame.origin.y + stretchedBox.borderTop + stretchedBox.paddingTop
            )
            let stretchedContentWidth = childFrame.width - stretchedBox.borderLeft - stretchedBox.paddingLeft - stretchedBox.paddingRight - stretchedBox.borderRight
            let stretchedContentHeight = childFrame.height - stretchedBox.borderTop - stretchedBox.paddingTop - stretchedBox.paddingBottom - stretchedBox.borderBottom
            // Percentages inside the item now resolve against the size
            // stretch just handed it.
            let savedStretchBase = percentHeightBase
            let savedCrossOverride = stretchedCrossOverride
            percentHeightBase = stretchedContentHeight
            let itemIsFlex = item.style.display == .flex || item.style.display == .inlineFlex
            let itemIsGrid = item.style.display == .grid || item.style.display == .inlineGrid
            if itemIsFlex || itemIsGrid {
                stretchedCrossOverride = stretchedContentHeight
                // the container algorithm places its border box at `parentContentOrigin` + its own margins and sizes it
                // from `availableWidth` - margins, so hand it the item's *margin* box — the border box made a
                // `margin-left: -12px` item lay its children out 12 px left of itself (a reference article page
                // actions).
                let origin = flexMarginBoxOrigin(item, borderBox: childFrame, containerWidth: contentWidth)
                // §9.7/§9.8: a row item re-runs at its used width (percentage
                // `width`/`min-width`/`max-width` must not re-resolve against it).
                if isRow, let pin = flexPinUsedWidth(item) {
                    flexRelayoutPinnedContainer(item.node, isFlex: itemIsFlex, availableWidth: origin.availableWidth,
                                                parentContentOrigin: origin.point, depth: depth + 1)
                    flexUnpinUsedWidth(pin)
                } else if itemIsFlex {
                    _ = layoutFlexContainer(item.node, style: item.style,
                                            availableWidth: origin.availableWidth,
                                            parentContentOrigin: origin.point,
                                            depth: depth + 1)
                } else {
                    _ = layoutGridContainer(item.node, style: item.style,
                                            availableWidth: origin.availableWidth,
                                            parentContentOrigin: origin.point,
                                            depth: depth + 1)
                }
                stretchedCrossOverride = savedCrossOverride
                results[item.node.id] = childFrame
                itemPlacedAtFinalOrigin = true
            } else {
                for grandchild in item.node.flatTreeChildren where grandchild.nodeType == .element {
                    guard let gcBoxed = styleMap[grandchild.id] else {
                        // No style: the old `?? ResolvedStyle()` default has no
                        // percentage heights, so it was always skipped.
                        continue
                    }
                    if gcBoxed.style.display == .none { continue }
                    if gcBoxed.style.position == .absolute || gcBoxed.style.position == .fixed { continue }
                    guard gcBoxed.style.heightPercent != nil || gcBoxed.style.minHeightPercent != nil else { continue }
                    // Laid out where the phase-5 pass had its content box: the relayout below moves every child from
                    // there, keeping its horizontal offset.
                    let phase5ContentOrigin = phase5Frame.map {
                        CGPoint(x: $0.minX + stretchedBox.borderLeft + stretchedBox.paddingLeft,
                                y: $0.minY + stretchedBox.borderTop + stretchedBox.paddingTop)
                    } ?? stretchedContentOrigin
                    // The item is at depth + 1, its children at depth + 2 (as phase 5 laid them out): depth + 1 made
                    // every layout-memo key of this relayout miss its phase-5 entry (incremental memo fix,
                    // `HYDRADOM_FLEX_STRETCH_DEPTH_LEGACY=1` = depth + 1).
                    _ = layoutNode(grandchild, availableWidth: stretchedContentWidth,
                                   parentContentOrigin: phase5ContentOrigin,
                                   depth: depth + (Self.flexStretchDepthLegacy ? 1 : 2))
                }
            }
            percentHeightBase = savedStretchBase
            // Re-layout block children within the stretched dimensions
            for grandchild in item.node.flatTreeChildren {
                guard let gcBoxed = styleMap[grandchild.id] else {
                    // The default style has no `margin: auto` — nothing to do.
                    continue
                }
                if gcBoxed.style.display == .none { continue }
                if gcBoxed.style.position == .absolute || gcBoxed.style.position == .fixed { continue }
                // Vertically center children that have margin:auto on y-axis
                if gcBoxed.style.marginAutoY, let gcRect = results[grandchild.id] {
                    let gcHeight = gcRect.height
                    let newGcY = stretchedContentOrigin.y + (stretchedContentHeight - gcHeight) / 2
                    let dy = newGcY - gcRect.origin.y
                    if abs(dy) > 0.1 {
                        offsetSubtree(grandchild, dx: 0, dy: dy)
                    }
                }
            }
        }

        // Re-layout children of this flex item with correct origin
        if !itemPlacedAtFinalOrigin {
            relayoutChildrenWithNewOrigin(item.node, frame: childFrame, depth: depth + 1,
                                          shiftOutOfFlow: true, previousFrame: phase5Frame)
        }
    }

    /// The width properties a row item's layout must not re-apply (`flexPinUsedWidth`).
    struct FlexPinnedWidth {
        let boxed: BoxedStyle
        let width: CGFloat?, widthPercent: CGFloat?, widthCalc: String?, widthSizing: CSSIntrinsicSize?
        let minWidth: CGFloat?, minWidthPercent: CGFloat?, minWidthCalc: String?, minWidthSizing: CSSIntrinsicSize?
        let maxWidth: CGFloat?, maxWidthPercent: CGFloat?, maxWidthCalc: String?, maxWidthSizing: CSSIntrinsicSize?
    }

    /// Flexbox 1 §9.7 + §9.8: a row item's post-flexing main size is its used width — `width`, `min-width` and
    /// `max-width` were already applied (§9.7 clamps against the *container's* size). When the item's own algorithm
    /// then lays it out, those properties must not be applied again: a percentage or `calc()` would resolve against the
    /// item's own size (the available width it is handed). So `width` is set to the used main size (the item's
    /// box-sizing convention, like `width`) and min/max cleared for that one layout; `flexUnpinUsedWidth` restores
    /// them. nil when the item declares none of them (auto width already fills).
    @inline(never)
    func flexPinUsedWidth(_ item: FlexItemInfo) -> FlexPinnedWidth? {
        guard let boxed = styleMap[item.node.id] else { return nil }
        let st = boxed.style
        guard st.width != nil || st.widthPercent != nil || st.widthCalcExpr != nil || st.widthSizing != nil
                || st.minWidth != nil || st.minWidthPercent != nil || st.minWidthCalcExpr != nil || st.minWidthSizing != nil
                || st.maxWidth != nil || st.maxWidthPercent != nil || st.maxWidthCalcExpr != nil || st.maxWidthSizing != nil
        else { return nil }
        let pin = FlexPinnedWidth(boxed: boxed,
                                  width: st.width, widthPercent: st.widthPercent, widthCalc: st.widthCalcExpr,
                                  widthSizing: st.widthSizing,
                                  minWidth: st.minWidth, minWidthPercent: st.minWidthPercent,
                                  minWidthCalc: st.minWidthCalcExpr, minWidthSizing: st.minWidthSizing,
                                  maxWidth: st.maxWidth, maxWidthPercent: st.maxWidthPercent,
                                  maxWidthCalc: st.maxWidthCalcExpr, maxWidthSizing: st.maxWidthSizing)
        boxed.style.width = item.mainSize
        boxed.style.widthPercent = nil; boxed.style.widthCalcExpr = nil; boxed.style.widthSizing = nil
        boxed.style.minWidth = nil; boxed.style.minWidthPercent = nil
        boxed.style.minWidthCalcExpr = nil; boxed.style.minWidthSizing = nil
        boxed.style.maxWidth = nil; boxed.style.maxWidthPercent = nil
        boxed.style.maxWidthCalcExpr = nil; boxed.style.maxWidthSizing = nil
        return pin
    }

    /// `flexPlaceItem`'s stretch re-layout of a flex/grid item under a width pin:
    /// the container algorithm reads the pinned style (kept out of
    /// `flexPlaceItem`'s frame — it is on the layout recursion path).
    @inline(never)
    func flexRelayoutPinnedContainer(_ node: HNode, isFlex: Bool, availableWidth: CGFloat,
                                     parentContentOrigin: CGPoint, depth: Int) {
        guard let boxed = styleMap[node.id] else { return }
        if isFlex {
            _ = layoutFlexContainer(node, style: boxed.style, availableWidth: availableWidth,
                                    parentContentOrigin: parentContentOrigin, depth: depth)
        } else {
            _ = layoutGridContainer(node, style: boxed.style, availableWidth: availableWidth,
                                    parentContentOrigin: parentContentOrigin, depth: depth)
        }
    }

    @inline(never)
    func flexUnpinUsedWidth(_ pin: FlexPinnedWidth) {
        let b = pin.boxed
        b.style.width = pin.width; b.style.widthPercent = pin.widthPercent
        b.style.widthCalcExpr = pin.widthCalc; b.style.widthSizing = pin.widthSizing
        b.style.minWidth = pin.minWidth; b.style.minWidthPercent = pin.minWidthPercent
        b.style.minWidthCalcExpr = pin.minWidthCalc; b.style.minWidthSizing = pin.minWidthSizing
        b.style.maxWidth = pin.maxWidth; b.style.maxWidthPercent = pin.maxWidthPercent
        b.style.maxWidthCalcExpr = pin.maxWidthCalc; b.style.maxWidthSizing = pin.maxWidthSizing
    }

    /// A column item laid out narrower than the container (fit-content: `align-self` other than stretch, `auto` cross
    /// margins) at `marginBoxWidth`: its percentage / `calc()` width, min-width and max-width resolve against the
    /// *container's* content box (Flexbox §9.2 / CSS 2.2 §10.2), not against that narrower width, which the item's own
    /// layout passes as its available width. They are pinned to the used width for that layout (as `flexPinUsedWidth`
    /// does for rows). a social site's dialog: `max-width: 90%` came out 90 % of 90 %. `HYDRADOM_FLEX_COLUMN_PIN_LEGACY=1` =
    /// no pin.
    static let flexColumnPinLegacy = ProcessInfo.processInfo.environment["HYDRADOM_FLEX_COLUMN_PIN_LEGACY"] == "1"

    func flexPinColumnWidth(_ node: HNode, marginBoxWidth: CGFloat, contentWidth: CGFloat) -> FlexPinnedWidth? {
        guard !Self.flexColumnPinLegacy, node.nodeType == .element, marginBoxWidth < contentWidth - 0.5,
              let boxed = styleMap[node.id] else { return nil }
        let st = boxed.style
        guard st.widthPercent != nil || st.widthCalcExpr != nil || st.minWidthPercent != nil
                || st.minWidthCalcExpr != nil || st.maxWidthPercent != nil || st.maxWidthCalcExpr != nil
        else { return nil }
        let m = resolveBoxModel(style: st, availableWidth: contentWidth)
        let borderBox = max(0, marginBoxWidth - m.marginLeft - m.marginRight)
        let used = st.boxSizing == .borderBox ? borderBox
            : max(0, borderBox - m.paddingLeft - m.paddingRight - m.borderLeft - m.borderRight)
        let pin = FlexPinnedWidth(boxed: boxed,
                                  width: st.width, widthPercent: st.widthPercent, widthCalc: st.widthCalcExpr,
                                  widthSizing: st.widthSizing,
                                  minWidth: st.minWidth, minWidthPercent: st.minWidthPercent,
                                  minWidthCalc: st.minWidthCalcExpr, minWidthSizing: st.minWidthSizing,
                                  maxWidth: st.maxWidth, maxWidthPercent: st.maxWidthPercent,
                                  maxWidthCalc: st.maxWidthCalcExpr, maxWidthSizing: st.maxWidthSizing)
        boxed.style.width = used
        boxed.style.widthPercent = nil; boxed.style.widthCalcExpr = nil; boxed.style.widthSizing = nil
        boxed.style.minWidth = nil; boxed.style.minWidthPercent = nil
        boxed.style.minWidthCalcExpr = nil; boxed.style.minWidthSizing = nil
        boxed.style.maxWidth = nil; boxed.style.maxWidthPercent = nil
        boxed.style.maxWidthCalcExpr = nil; boxed.style.maxWidthSizing = nil
        return pin
    }

    /// The margin-box origin and width of a placed flex item whose own container algorithm re-runs at its final frame
    /// (`flexPlaceItem`): what `layoutFlexContainer`/`layoutGridContainer` take as `parentContentOrigin` and
    /// `availableWidth` to land the border box on `borderBox`.
    @inline(never)
    func flexMarginBoxOrigin(_ item: FlexItemInfo, borderBox: CGRect,
                             containerWidth: CGFloat) -> (point: CGPoint, availableWidth: CGFloat) {
        let m = resolveBoxModel(style: item.style, availableWidth: containerWidth)
        return (CGPoint(x: borderBox.minX - m.marginLeft, y: borderBox.minY - m.marginTop),
                borderBox.width + m.marginLeft + m.marginRight)
    }

    // MARK: Phase 9 — the container's own size, abspos children

    func flexFinishContainer(_ s: inout FlexLayoutState, style: ResolvedStyle) -> CGSize {
        let node = s.node
        let box = s.box
        let contentWidth = s.contentWidth
        let parentContentOrigin = s.parentContentOrigin
        let availableWidth = s.availableWidth

        // Restore the parent's percentage base before resolving our own height.
        percentHeightBase = s.savedPercentBase

        // Resolve container height (phase 6: `flexUsedContentHeight`)
        let clampedContentHeight = s.usedContentHeight
        let borderBoxFrame = CGRect(
            x: parentContentOrigin.x + box.marginLeft,
            y: parentContentOrigin.y + box.marginTop,
            width: box.borderLeft + box.paddingLeft + contentWidth + box.paddingRight + box.borderRight,
            height: box.borderTop + box.paddingTop + clampedContentHeight + box.paddingBottom + box.borderBottom
        )

        var finalFrame = borderBoxFrame
        if let marginX = blockInlineAxisOffset(node, style: style, box: box,
                                               borderBoxWidth: finalFrame.width,
                                               contentWidth: contentWidth,
                                               availableWidth: availableWidth) {
            let newX = parentContentOrigin.x + marginX
            let dx = newX - finalFrame.origin.x
            finalFrame.origin.x = newX
            if abs(dx) > 0.1 {
                for child in PseudoElementStore.shared.flowChildren(of: node) {
                    offsetSubtree(child, dx: dx, dy: 0)
                }
            }
        }

        results[node.id] = finalFrame

        // position:relative: visually offset without affecting normal flow
        applyRelativeOffset(node: node, style: style, availableWidth: availableWidth)

        // Layout absolute children (use potentially-shifted frame)
        let actualFlexFrame = results[node.id] ?? finalFrame
        // CSS 2.1 §10.1: the containing block of an absolutely positioned box is the *padding* box of its nearest
        // positioned ancestor — not the content box. Using the content box made `top:0` land below the padding and
        // `height:100%` resolve to the content height (a product site's hero `.tile-link` / `.tile-image- wrapper` were
        // 39px low and 82px short).
        let containingOrigin = CGPoint(
            x: actualFlexFrame.origin.x + box.borderLeft,
            y: actualFlexFrame.origin.y + box.borderTop
        )
        let containingSize = CGSize(
            width: box.paddingLeft + contentWidth + box.paddingRight,
            height: box.paddingTop + clampedContentHeight + box.paddingBottom
        )

        noteStickyBox(node, style: style)

        flexAbsoluteStaticPositions(&s, style: style, frame: actualFlexFrame)

        placeAbsoluteChildren(
            s.absoluteChildren,
            containerStyle: style,
            containingOrigin: containingOrigin,
            containingSize: containingSize,
            containerFrame: actualFlexFrame,
            queueMark: s.absQueueMark,
            containerNode: node,
            depth: s.depth + 1
        )

        let totalHeight = box.marginTop + finalFrame.height + box.marginBottom
        let totalWidth = box.marginLeft + finalFrame.width + box.marginRight
        return CGSize(width: totalWidth, height: totalHeight)
    }

    /// Flexbox 1 §4.1: the static position of an absolutely positioned child is where it would sit as the sole flex
    /// item of a container of its used size — its border box aligned by `justify-content` and its own `align-self` in
    /// the (final) content box, as WebKit's `staticMainAxisPositionForPositionedChild` /
    /// `staticCrossAxisPositionForPositionedChild` do (the positioned layout then adds the margins; `stretch` and
    /// baselines are start). The size is measured only when the alignment is not at the content box's top-left.
    @inline(never)
    func flexAbsoluteStaticPositions(_ s: inout FlexLayoutState, style: ResolvedStyle, frame: CGRect) {
        guard !s.absoluteChildren.isEmpty else { return }
        let contentHeight = s.usedContentHeight
        let box = s.box
        let origin = CGPoint(x: frame.minX + box.borderLeft + box.paddingLeft,
                             y: frame.minY + box.borderTop + box.paddingTop)
        let axes = flexAxes(style, isRow: s.isRow)
        let justify = style.justifyContent
        let paddingBoxWidth = box.paddingLeft + s.contentWidth + box.paddingRight
        for k in s.absoluteChildren.indices {
            let child = s.absoluteChildren[k].0
            let childStyle = s.absoluteChildren[k].1
            let align = flexCrossAlign(childStyle.alignSelf.resolved(style.alignItems),
                                       itemRTL: childStyle.direction == .rtl, axes: axes)
            // Fraction of the cross free space before the cross start (a
            // stretched box stays at the physical start, as in WebKit).
            let crossFraction: CGFloat = align == .flexEnd || align == .lastBaseline ? 1 : (align == .center ? 0.5 : 0)
            let crossPhysical: CGFloat? = align == .stretch ? 0 : nil
            let mainAtOrigin = (axes.mainMirrored ? 1 - flexJustifyOffsets(justify, free: 1, count: 1, axes: axes).lead
                                                  : flexJustifyOffsets(justify, free: 1, count: 1, axes: axes).lead) == 0
            let crossAtOrigin = crossPhysical != nil || (axes.crossMirrored ? 1 - crossFraction : crossFraction) == 0
            if mainAtOrigin && crossAtOrigin {
                s.absoluteChildren[k].2 = origin
                continue
            }
            let size = flexAbsoluteBorderBox(child, style: childStyle, containingWidth: paddingBoxWidth,
                                             depth: s.depth + 1)
            let mainFree = s.isRow ? s.contentWidth - size.width : contentHeight - size.height
            let crossFree = s.isRow ? contentHeight - size.height : s.contentWidth - size.width
            let lead = flexJustifyOffsets(justify, free: mainFree, count: 1, axes: axes).lead
            let mainOffset = axes.mainMirrored ? mainFree - lead : lead
            let crossOffset = crossPhysical
                ?? (axes.crossMirrored ? crossFree * (1 - crossFraction) : crossFree * crossFraction)
            s.absoluteChildren[k].2 = s.isRow
                ? CGPoint(x: origin.x + mainOffset, y: origin.y + crossOffset)
                : CGPoint(x: origin.x + crossOffset, y: origin.y + mainOffset)
        }
    }

    /// The border-box size an absolutely positioned child will get (its
    /// intrinsic, or specified, size less its margins).
    @inline(never)
    func flexAbsoluteBorderBox(_ node: HNode, style: ResolvedStyle, containingWidth: CGFloat,
                               depth: Int) -> CGSize {
        let outer = measureIntrinsicSize(node, style: style, availableWidth: containingWidth, depth: depth)
        let b = resolveBoxModel(style: style, availableWidth: containingWidth)
        return CGSize(width: max(0, outer.width - b.marginLeft - b.marginRight),
                      height: max(0, outer.height - b.marginTop - b.marginBottom))
    }
}

/// The used margins of every flex item — `auto` ones resolved by Flexbox 1 §8.1 — as the last flex layout placed it.
/// `ComputedStyleSerializer` cannot see the flex placement (it only has the item's box and its parent's content box,
/// and would apply the block §10.3.3 rules), so `VisualComparisonEngine` hands these to it. Layout runs on its own
/// threads, hence the lock; bounded so it cannot grow without end.
enum FlexItemUsedMargins {
    /// perf sweep (PerfTrace summary): live entries.
    static var perfCount: Int { lock.lock(); defer { lock.unlock() }; return store.count }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var store: [UUID: CSSEdgeInsets] = [:]

    static func record(_ id: UUID, _ margins: CSSEdgeInsets) {
        lock.lock()
        if store.count > 50_000 { store.removeAll(keepingCapacity: false) }
        store[id] = margins
        lock.unlock()
    }

    static func margins(of id: UUID) -> CSSEdgeInsets? {
        lock.lock()
        defer { lock.unlock() }
        return store[id]
    }
}

// MARK: - Gaps (Box Alignment 3 §8)

extension ResolvedStyle {
    /// Used `row-gap`: a percentage of `percentBase` (the container's definite
    /// content height; nil = indefinite, which resolves to 0), else the length.
    func usedRowGap(percentBase: CGFloat?) -> CGFloat {
        if let p = rowGapPercent { return (percentBase ?? 0) * p }
        return rowGap ?? gap
    }

    /// Used `column-gap`: a percentage of the container's content width.
    func usedColumnGap(percentBase: CGFloat?) -> CGFloat {
        if let p = columnGapPercent { return (percentBase ?? 0) * p }
        return columnGap ?? gap
    }
}

// MARK: - Row flex measurement

extension CSSLayoutEngine {
    /// Flexbox §9.2 + §9.7 for one `nowrap` row line, without laying anything out: every item's used outer (margin-box)
    /// width in a container whose content box is `innerWidth` wide. `measureIntrinsicSize` measures each item's height
    /// at that width — a row flexbox nested in a column flexbox used to be measured with every item at the full width
    /// (unflexed), so `flex: 1 0` cells came out one line tall and the rows overlapped.
    @inline(never)
    func flexMeasuredRowOuterWidths(_ children: [HNode], container: ResolvedStyle,
                                    innerWidth: CGFloat, depth: Int) -> (used: [CGFloat], hypothetical: [CGFloat]) {
        let n = children.count
        var base = [CGFloat](repeating: 0, count: n)
        var hyp = base, lo = base, hi = base, margins = base, grow = base, shrink = base
        for (i, child) in children.enumerated() {
            let st = styleMap[child.id]?.style ?? ResolvedStyle()
            let isElement = child.nodeType == .element
            let edges = isElement ? st.padding.left + st.padding.right
                + (st.border.leftWidth ?? st.border.width) + (st.border.rightWidth ?? st.border.width) : 0
            let contentBox = st.boxSizing == .contentBox
            func border(_ v: CGFloat) -> CGFloat { contentBox ? v + edges : max(v, edges) }
            margins[i] = isElement ? intrinsicMarginContribution(child, st) : 0
            let specified = isElement ? resolveWidth(style: st, availableWidth: innerWidth).map(border) : nil
            func content() -> CGFloat {
                child.nodeType == .text ? flexTextItemMaxContentWidth(child)
                    : measureMaxContentWidth(child, style: st, depth: depth + 1, ignoringSpecifiedWidth: true)
            }
            switch isElement ? st.flexBasis : .auto {
            case .length(let px): base[i] = border(px)
            case .percent(let p): base[i] = border(innerWidth * p)
            case .auto: base[i] = specified ?? content()
            case .content: base[i] = content()
            }
            let maxW = resolveMaxWidth(style: st, availableWidth: innerWidth)
            hi[i] = isElement && maxW < .greatestFiniteMagnitude ? border(maxW) : .greatestFiniteMagnitude
            if isElement, st.minWidth != nil || st.minWidthPercent != nil || st.minWidthCalcExpr != nil {
                lo[i] = border(resolveMinWidth(style: st, availableWidth: innerWidth))
            } else if isElement && st.isScrollContainer {
                lo[i] = edges
            } else {
                // §4.5: the content size suggestion, capped by the specified size.
                var m = child.nodeType == .text ? content()
                    : measureMinContentWidth(child, style: st, depth: depth + 1, ignoringSpecifiedWidth: true)
                if let specified { m = min(m, specified) }
                lo[i] = min(max(m, edges), hi[i])
            }
            hyp[i] = min(max(base[i], lo[i]), hi[i])
            grow[i] = isElement ? st.flexGrow : 0
            shrink[i] = isElement ? st.flexShrink : 1
        }
        let gap = container.usedColumnGap(percentBase: innerWidth) * CGFloat(max(0, n - 1))
        let available = innerWidth - gap - margins.reduce(0, +)
        let growing = hyp.reduce(0, +) < available
        var target = hyp
        var frozen = (0..<n).map { i in
            (growing ? grow[i] : shrink[i]) == 0 || (growing && base[i] > hyp[i]) || (!growing && base[i] < hyp[i])
        }
        let initialFree = available - (0..<n).reduce(0) { $0 + (frozen[$1] ? target[$1] : base[$1]) }
        var rounds = 0
        while frozen.contains(false), rounds <= n {
            rounds += 1
            var free = available - (0..<n).reduce(0) { $0 + (frozen[$1] ? target[$1] : base[$1]) }
            let factorSum = (0..<n).reduce(CGFloat(0)) { $0 + (frozen[$1] ? 0 : (growing ? grow[$1] : shrink[$1])) }
            if factorSum < 1, abs(initialFree * factorSum) < abs(free) { free = initialFree * factorSum }
            let scaledSum = (0..<n).reduce(CGFloat(0)) { $0 + (frozen[$1] ? 0 : shrink[$1] * base[$1]) }
            var violation: CGFloat = 0
            var clamped = target
            for i in 0..<n where !frozen[i] {
                var t = base[i]
                if growing, factorSum > 0 { t += free * grow[i] / factorSum }
                if !growing, scaledSum > 0 { t += free * shrink[i] * base[i] / scaledSum }
                target[i] = t
                clamped[i] = min(max(t, lo[i]), hi[i])
                violation += clamped[i] - t
            }
            for i in 0..<n where !frozen[i] {
                let isMin = clamped[i] > target[i], isMax = clamped[i] < target[i]
                if abs(violation) < 0.01 || (violation > 0 && isMin) || (violation < 0 && isMax) {
                    frozen[i] = true
                }
                target[i] = clamped[i]
            }
        }
        return ((0..<n).map { target[$0] + margins[$0] }, (0..<n).map { hyp[$0] + margins[$0] })
    }

    /// An item's measured height when it is `outerWidth` wide (margin box):
    /// an `auto` width fills it, a declared one becomes the flexed size, as in
    /// phase 5. Out of line: the style copy stays out of the recursive
    /// `measureIntrinsicSize` frame.
    @inline(never)
    func flexRowItemHeightAtUsedWidth(_ child: HNode, outerWidth: CGFloat, containerWidth: CGFloat,
                                      depth: Int) -> CGFloat {
        var st = styleMap[child.id]?.style ?? ResolvedStyle()
        if child.nodeType == .element, resolveWidth(style: st, availableWidth: containerWidth) != nil {
            let edges = st.padding.left + st.padding.right
                + (st.border.leftWidth ?? st.border.width) + (st.border.rightWidth ?? st.border.width)
            let border = outerWidth - intrinsicMarginContribution(child, st)
            st.width = st.boxSizing == .contentBox ? max(0, border - edges) : border
            st.widthPercent = nil
            st.widthCalcExpr = nil
        }
        return measureIntrinsicSize(child, style: st, availableWidth: outerWidth, depth: depth).height
    }
}

