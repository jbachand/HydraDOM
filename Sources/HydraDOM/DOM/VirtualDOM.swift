import Foundation
import SwiftUI

/// A compact virtual DOM snapshot optimized for fast incremental updates.
///
/// Instead of storing a duplicated tree structure, it tracks per-node render tokens
/// generated from node-local signatures (attributes/text/style + direct child order).
/// SwiftUI uses these tokens to skip recomputing unchanged branches.
public struct VirtualDOMSnapshot: Sendable {
    public let nodeRenderTokens: [UUID: Int]
    public let dirtyNodeIDs: Set<UUID>

    public init(nodeRenderTokens: [UUID: Int], dirtyNodeIDs: Set<UUID>) {
        self.nodeRenderTokens = nodeRenderTokens
        self.dirtyNodeIDs = dirtyNodeIDs
    }

    public static let empty = VirtualDOMSnapshot(nodeRenderTokens: [:], dirtyNodeIDs: [])
}

/// Result of the pure signature collection pass, computed off main thread.
struct FullSignatureResult: Sendable {
    let currentSignatures: [UUID: Int]
    let allNodeIDs: Set<UUID>
}

@MainActor
final class VirtualDOMCoordinator {
    private var previousNodeSignatures: [UUID: Int] = [:]
    private var nodeRenderTokens: [UUID: Int] = [:]

    /// Counter for incremental builds since last full prune.
    private var incrementalBuildsSinceLastPrune = 0
    /// Prune stale entries every N incremental builds to bound dictionary growth.
    private let pruneInterval = 10

    func reset() {
        previousNodeSignatures.removeAll()
        nodeRenderTokens.removeAll()
        incrementalBuildsSinceLastPrune = 0
    }

    func buildSnapshot(
        root: HNode,
        styleMap: [UUID: ResolvedStyle],
        mutatedNodeIDs: Set<UUID>,
        forceAllDirty: Bool = false,
        compareAll: Bool = false
    ) -> VirtualDOMSnapshot {
        // Fast path: when we know exactly which nodes were mutated (e.g. batched style updates), only recompute
        // signatures for those nodes instead of walking the entire tree. `compareAll` (search results page perf fix):
        // every node's signature is recomputed and only the changed ones (plus the mutated) are dirty — a
        // whole-document cascade that changed few styles (a new `@property`) then patches instead of marking everything
        // dirty.
        if !forceAllDirty && !compareAll && !mutatedNodeIDs.isEmpty && !previousNodeSignatures.isEmpty {
            return buildIncrementalSnapshot(
                root: root,
                styleMap: styleMap,
                mutatedNodeIDs: mutatedNodeIDs
            )
        }

        let result = Self.collectSignaturesStatic(
            from: root,
            styleMap: styleMap,
            previousCapacity: previousNodeSignatures.count
        )

        return applyFullSignatures(result, forceAllDirty: forceAllDirty, mutatedNodeIDs: mutatedNodeIDs)
    }

    /// Build a snapshot for the initial load with heavy computation performed
    /// off the main thread. The signature collection (tree walk + hashing) runs
    /// on a background thread; only the lightweight state update happens on
    /// @MainActor.
    func buildSnapshotAsync(
        root: HNode,
        styleMap: [UUID: ResolvedStyle]
    ) async -> VirtualDOMSnapshot {
        let capacity = previousNodeSignatures.count

        let result = await Task.detached(priority: .userInitiated) {
            Self.collectSignaturesStatic(
                from: root,
                styleMap: styleMap,
                previousCapacity: capacity
            )
        }.value

        return applyFullSignatures(result, forceAllDirty: true, mutatedNodeIDs: [])
    }

    /// `buildSnapshotAsync` with the caller parked (perf fix: layout reads
    /// immutable inputs, no DOM race). The signature walk reads every node's
    /// `attributes` and text, which script and image decodes mutate on the main
    /// thread; awaiting it let them run meanwhile (a data race) and put a
    /// suspension between the refresh's cascade and its layout. The walk still
    /// runs on an 8 MB-stack thread (it recurses per DOM level).
    func buildSnapshotBlocking(
        root: HNode,
        styleMap: [UUID: ResolvedStyle],
        stackSize: Int
    ) -> VirtualDOMSnapshot {
        let capacity = previousNodeSignatures.count
        var result: FullSignatureResult?
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            result = Self.collectSignaturesStatic(from: root, styleMap: styleMap, previousCapacity: capacity)
            done.signal()
        }
        thread.stackSize = stackSize
        thread.qualityOfService = .userInteractive
        thread.name = "VirtualDOM.signatures"
        thread.start()
        done.wait()
        return applyFullSignatures(result ?? FullSignatureResult(currentSignatures: [:], allNodeIDs: []),
                                   forceAllDirty: true, mutatedNodeIDs: [])
    }

    /// perf fix (async style/layout): the signature walk of an initial full
    /// resolution, run by the background style + layout pass on its own thread
    /// (it reads the DOM; the engine's DOM is reader-safe) ...
    nonisolated static func collectFullSignatures(root: HNode, styleMap: [UUID: ResolvedStyle]) -> FullSignatureResult {
        collectSignaturesStatic(from: root, styleMap: styleMap, previousCapacity: 0)
    }

    /// ... and applied on the main thread at the pass's commit.
    func applyPrecomputedFullSignatures(_ result: FullSignatureResult) -> VirtualDOMSnapshot {
        applyFullSignatures(result, forceAllDirty: true, mutatedNodeIDs: [])
    }

    /// Pure, nonisolated computation of node signatures. Safe to call off main thread.
    private nonisolated static func collectSignaturesStatic(
        from root: HNode,
        styleMap: [UUID: ResolvedStyle],
        previousCapacity: Int
    ) -> FullSignatureResult {
        var currentSignatures: [UUID: Int] = [:]
        currentSignatures.reserveCapacity(previousCapacity)
        var allNodeIDs: Set<UUID> = []
        allNodeIDs.reserveCapacity(previousCapacity)

        collectSignaturesRecursive(from: root, styleMap: styleMap, into: &currentSignatures, allNodeIDs: &allNodeIDs)

        return FullSignatureResult(
            currentSignatures: currentSignatures,
            allNodeIDs: allNodeIDs
        )
    }

    /// Lightweight main-actor-only state update after signature collection.
    private func applyFullSignatures(
        _ result: FullSignatureResult,
        forceAllDirty: Bool,
        mutatedNodeIDs: Set<UUID>
    ) -> VirtualDOMSnapshot {
        var dirtyNodeIDs: Set<UUID> = []
        for nodeID in result.allNodeIDs {
            let newSignature = result.currentSignatures[nodeID] ?? 0
            let oldSignature = previousNodeSignatures[nodeID]
            if forceAllDirty || oldSignature != newSignature || mutatedNodeIDs.contains(nodeID) {
                nodeRenderTokens[nodeID, default: 0] += 1
                dirtyNodeIDs.insert(nodeID)
            }
        }

        let deletedNodeIDs = Set(nodeRenderTokens.keys).subtracting(result.allNodeIDs)
        for nodeID in deletedNodeIDs {
            nodeRenderTokens.removeValue(forKey: nodeID)
            previousNodeSignatures.removeValue(forKey: nodeID)
        }

        previousNodeSignatures = result.currentSignatures

        return VirtualDOMSnapshot(
            nodeRenderTokens: nodeRenderTokens,
            dirtyNodeIDs: dirtyNodeIDs
        )
    }

    /// Incremental snapshot: only recompute signatures for mutated nodes and
    /// any newly discovered descendants that don't have previous signatures.
    private func buildIncrementalSnapshot(
        root: HNode,
        styleMap: [UUID: ResolvedStyle],
        mutatedNodeIDs: Set<UUID>
    ) -> VirtualDOMSnapshot {
        // Periodically prune stale entries to prevent unbounded growth.
        incrementalBuildsSinceLastPrune += 1
        if incrementalBuildsSinceLastPrune >= pruneInterval {
            incrementalBuildsSinceLastPrune = 0
            pruneStaleEntries(root: root)
        }

        var nodeIndex: [UUID: HNode] = [:]
        indexNodes(from: root, ids: mutatedNodeIDs, into: &nodeIndex)

        var dirtyNodeIDs = Set<UUID>(minimumCapacity: mutatedNodeIDs.count)

        // Collect all nodes that need signature recomputation: the explicitly
        // mutated set plus any of their descendants that are new (no previous
        // signature). This handles appendChild/insertBefore adding subtrees.
        var nodesToProcess: [(UUID, HNode)] = []
        nodesToProcess.reserveCapacity(mutatedNodeIDs.count * 2)

        for nodeID in mutatedNodeIDs {
            guard let node = nodeIndex[nodeID] else { continue }
            nodesToProcess.append((nodeID, node))
        }

        // Also discover newly added children of mutated nodes. Walk one level
        // of children for each mutated node; any child without a previous
        // signature is new and needs processing (along with its subtree).
        var newNodeQueue: [HNode] = []
        for (_, node) in nodesToProcess {
            for child in node.children {
                if previousNodeSignatures[child.id] == nil {
                    newNodeQueue.append(child)
                }
            }
        }
        // BFS to capture entire subtrees of newly added nodes.
        while !newNodeQueue.isEmpty {
            let node = newNodeQueue.removeFirst()
            nodesToProcess.append((node.id, node))
            for child in node.children {
                if previousNodeSignatures[child.id] == nil {
                    newNodeQueue.append(child)
                }
            }
        }

        for (nodeID, node) in nodesToProcess {
            let newSignature = Self.nodeSignatureStatic(node, styleMap: styleMap)
            if previousNodeSignatures[nodeID] != newSignature {
                previousNodeSignatures[nodeID] = newSignature
                nodeRenderTokens[nodeID, default: 0] += 1
                dirtyNodeIDs.insert(nodeID)
            }
        }

        // Propagate dirty status up through ancestors to the root.
        // NodeRenderer's fast-path skips non-dirty nodes entirely, so if a
        // parent isn't marked dirty SwiftUI will never recurse into it to
        // discover its dirty children. We must ensure every ancestor of a
        // dirty node is also dirty so the tree traversal reaches the
        // changed leaves.
        //
        // We walk the HNode.parent chain (weak refs set during parsing)
        // which doesn't require the nodeIndex lookup table.
        var ancestorsToMark = Set<UUID>()
        // Build a quick lookup from the nodes we already processed.
        var processedNodes: [UUID: HNode] = [:]
        processedNodes.reserveCapacity(nodesToProcess.count)
        for (id, node) in nodesToProcess {
            processedNodes[id] = node
        }
        for dirtyID in dirtyNodeIDs {
            let dirtyNode = processedNodes[dirtyID] ?? nodeIndex[dirtyID]
            guard let dirtyNode else { continue }
            var ancestor = dirtyNode.parent
            while let current = ancestor {
                if dirtyNodeIDs.contains(current.id) || ancestorsToMark.contains(current.id) {
                    break // already dirty, all further ancestors will be too
                }
                ancestorsToMark.insert(current.id)
                ancestor = current.parent
            }
        }
        for ancestorID in ancestorsToMark {
            nodeRenderTokens[ancestorID, default: 0] += 1
            dirtyNodeIDs.insert(ancestorID)
        }

        // Prune signatures for nodes that were removed (parent mutated but
        // child no longer exists). Check mutated parents' children against
        // stored signatures.
        for nodeID in mutatedNodeIDs {
            guard let node = nodeIndex[nodeID] else {
                // Node itself was removed — clean up its signature.
                previousNodeSignatures.removeValue(forKey: nodeID)
                nodeRenderTokens.removeValue(forKey: nodeID)
                continue
            }
            // For nodes whose child list changed, the signature hash includes
            // child IDs, so the parent is already dirty. No extra work needed
            // since removed nodes simply won't appear in future snapshots.
            _ = node // silence unused warning
        }

        return VirtualDOMSnapshot(
            nodeRenderTokens: nodeRenderTokens,
            dirtyNodeIDs: dirtyNodeIDs
        )
    }

    /// Periodically sweep the live tree and remove entries for nodes that
    /// no longer exist. This prevents unbounded growth of the signature
    /// and token dictionaries when heavy JS mutations create and destroy
    /// many elements (e.g. innerHTML = '' followed by bulk createElement).
    private func pruneStaleEntries(root: HNode) {
        var liveIDs = Set<UUID>(minimumCapacity: nodeRenderTokens.count)
        func collectIDs(_ node: HNode) {
            liveIDs.insert(node.id)
            for child in node.children { collectIDs(child) }
        }
        collectIDs(root)

        let staleCount = nodeRenderTokens.count - liveIDs.count
        guard staleCount > 0 else { return }

        for id in nodeRenderTokens.keys where !liveIDs.contains(id) {
            nodeRenderTokens.removeValue(forKey: id)
            previousNodeSignatures.removeValue(forKey: id)
        }
    }

    /// Walk tree collecting HNode references for a specific set of IDs.
    /// Also collects immediate children of found nodes to support structural
    /// mutation detection (appendChild, removeChild).
    private func indexNodes(from node: HNode, ids: Set<UUID>, into index: inout [UUID: HNode]) {
        if ids.contains(node.id) {
            index[node.id] = node
            // Also index direct children so the incremental path can discover
            // newly added nodes without a full tree walk.
            for child in node.children {
                index[child.id] = child
            }
        }
        for child in node.children {
            indexNodes(from: child, ids: ids, into: &index)
        }
    }

    /// Nonisolated recursive signature collector. Can safely run off main thread.
    private nonisolated static func collectSignaturesRecursive(
        from node: HNode,
        styleMap: [UUID: ResolvedStyle],
        into signatures: inout [UUID: Int],
        allNodeIDs: inout Set<UUID>
    ) {
        allNodeIDs.insert(node.id)

        for child in node.children {
            collectSignaturesRecursive(from: child, styleMap: styleMap, into: &signatures, allNodeIDs: &allNodeIDs)
        }

        signatures[node.id] = nodeSignatureStatic(node, styleMap: styleMap)
    }

    private nonisolated static func nodeSignatureStatic(_ node: HNode, styleMap: [UUID: ResolvedStyle]) -> Int {
        var hasher = Hasher()
        hasher.combine(node.id)
        hasher.combine(node.nodeType)
        hasher.combine(node.tagName ?? "")
        hasher.combine(node.textContent ?? "")

        // Hash attribute count + individual keys/values without sorting.
        // Hasher is order-sensitive, but we use XOR to make the attributes
        // hash order-independent without allocating a sorted array.
        let attrs = node.attributes
        hasher.combine(attrs.count)
        var attrHash = 0
        for (key, value) in attrs {
            var kv = Hasher()
            kv.combine(key)
            kv.combine(value)
            attrHash ^= kv.finalize()
        }
        hasher.combine(attrHash)

        if let style = styleMap[node.id] {
            hasher.combine(style.renderSignature)
        } else {
            hasher.combine(0)
        }

        for child in node.children {
            hasher.combine(child.id)
        }

        return hasher.finalize()
    }
}

private extension ResolvedStyle {
    var renderSignature: Int {
        var hasher = Hasher()

        // Layout enums — direct Hashable, no String(describing:) allocation
        hasher.combine(display)
        hasher.combine(flexDirection)
        hasher.combine(flexWrap)
        hasher.combine(justifyContent)
        hasher.combine(alignItems)
        hasher.combine(flexGrow)
        hasher.combine(flexShrink)
        hasher.combine(order)
        hasher.combine(gap)
        hasher.combine(rowGap ?? -1)
        hasher.combine(columnGap ?? -1)

        // Dimensions
        hasher.combine(width ?? -1)
        hasher.combine(height ?? -1)
        hasher.combine(minWidth ?? -1)
        hasher.combine(maxWidth ?? -1)
        hasher.combine(minHeight ?? -1)
        hasher.combine(maxHeight ?? -1)
        hasher.combine(widthPercent ?? -1)
        hasher.combine(heightPercent ?? -1)
        hasher.combine(minWidthPercent ?? -1)
        hasher.combine(maxWidthPercent ?? -1)
        hasher.combine(minHeightPercent ?? -1)
        hasher.combine(maxHeightPercent ?? -1)
        hasher.combine(widthCalcExpr)
        hasher.combine(heightCalcExpr)
        hasher.combine(minWidthCalcExpr)
        hasher.combine(maxWidthCalcExpr)
        hasher.combine(minHeightCalcExpr)
        hasher.combine(maxHeightCalcExpr)
        hasher.combine(aspectRatio ?? -1)

        // Box model — Hashable structs
        hasher.combine(padding)
        hasher.combine(margin)
        hasher.combine(marginAutoLeft)
        hasher.combine(marginAutoRight)
        hasher.combine(marginAutoTop)
        hasher.combine(marginAutoBottom)

        // Border (contains Color — hash non-Color fields directly)
        hasher.combine(border.width)
        hasher.combine(border.style)
        hasher.combine(border.topWidth ?? -1)
        hasher.combine(border.rightWidth ?? -1)
        hasher.combine(border.bottomWidth ?? -1)
        hasher.combine(border.leftWidth ?? -1)
        hasher.combine(borderRadius)

        // Colors — String(describing:) only for Color values (not Hashable)
        hashColor(color, into: &hasher)
        hashColor(backgroundColor, into: &hasher)
        hashColor(border.color, into: &hasher)
        hashOptionalColor(border.topColor, into: &hasher)
        hashOptionalColor(border.rightColor, into: &hasher)
        hashOptionalColor(border.bottomColor, into: &hasher)
        hashOptionalColor(border.leftColor, into: &hasher)

        hasher.combine(backgroundImageLayers.count)
        for layer in backgroundImageLayers {
            hasher.combine(layer.url ?? "")
            hasher.combine(layer.gradient?.signature ?? "")
        }

        // Typography
        hasher.combine(fontSize ?? -1)
        hasher.combine(fontFamily ?? "")
        hasher.combine(fontStyle ?? "")
        hasher.combine(textAlign)
        hasher.combine(textDecoration)
        hasher.combine(textShadows)
        hasher.combine(lineHeight ?? -1)
        hasher.combine(letterSpacing ?? -1)
        hasher.combine(whiteSpace)
        hasher.combine(textTransform)
        hasher.combine(lineClamp ?? -1)
        hasher.combine(textOverflowEllipsis)
        // Font.Weight — use rawValue-style hashing
        if let weight = fontWeight {
            hasher.combine(String(describing: weight))
        } else {
            hasher.combine(-1)
        }

        // Visual enums — direct Hashable
        hasher.combine(opacity)
        hasher.combine(overflow)
        hasher.combine(overflowX)
        hasher.combine(overflowY)
        hasher.combine(visibility)
        hasher.combine(visibilitySpecified)
        hasher.combine(objectFit)
        hasher.combine(pointerEvents)

        // Position — direct Hashable
        hasher.combine(position)
        hasher.combine(top ?? -1)
        hasher.combine(right ?? -1)
        hasher.combine(bottom ?? -1)
        hasher.combine(left ?? -1)
        hasher.combine(zIndex ?? Int.min)
        hasher.combine(transform)

        // Box shadow
        if let shadow = boxShadow {
            hasher.combine(shadow.offsetX)
            hasher.combine(shadow.offsetY)
            hasher.combine(shadow.blur)
            hasher.combine(shadow.spread)
            hasher.combine(shadow.inset)
            hashColor(shadow.color, into: &hasher)
        } else {
            hasher.combine(-1 as Int)
        }

        // Background longhand lists
        hasher.combine(backgroundSizes)
        hasher.combine(backgroundRepeats)
        hasher.combine(backgroundPositions)
        hasher.combine(backgroundOrigins)
        hasher.combine(backgroundClips)
        hasher.combine(backgroundAttachments)
        hasher.combine(backgroundBlendModes)

        // Grid — direct Hashable
        hasher.combine(gridTemplateColumns)
        hasher.combine(gridTemplateRows)
        hasher.combine(gridColumn)
        hasher.combine(gridRow)
        hasher.combine(gridExtras)   // names, placements, subgrid

        // List
        hasher.combine(listStyleType ?? "")

        // Pseudo-elements
        hasher.combine(beforeContent ?? "")
        hasher.combine(afterContent ?? "")
        if let p = beforePseudo { hasher.combine(p.content); hasher.combine(p.style.renderSignature) }
        if let p = afterPseudo { hasher.combine(p.content); hasher.combine(p.style.renderSignature) }
        hashOptionalColor(placeholderColor, into: &hasher)
        hasher.combine(placeholderOpacity ?? 0)
        hashOptionalColor(markerColor, into: &hasher)
        hasher.combine(markerFontSize ?? 0)
        hasher.combine(markerContent ?? "")

        // Misc enums — direct Hashable
        hasher.combine(wordBreak)
        hasher.combine(overflowWrap)
        hasher.combine(userSelect)
        hasher.combine(cssFloat)

        // Filter — Hashable struct
        hasher.combine(filter)

        // Custom properties — XOR for order-independent hashing (no sort alloc)
        hasher.combine(customProperties.count)
        var propsHash = 0
        for (key, value) in customProperties {
            var kv = Hasher()
            kv.combine(key)
            kv.combine(value)
            propsHash ^= kv.finalize()
        }
        hasher.combine(propsHash)

        return hasher.finalize()
    }

    private func hashColor(_ color: Color, into hasher: inout Hasher) {
        hasher.combine(String(describing: color))
    }

    private func hashColor(_ color: Color?, into hasher: inout Hasher) {
        if let color {
            hasher.combine(String(describing: color))
        } else {
            hasher.combine(0 as Int)
        }
    }

    private func hashOptionalColor(_ color: Color?, into hasher: inout Hasher) {
        if let color {
            hasher.combine(1)
            hasher.combine(String(describing: color))
        } else {
            hasher.combine(0 as Int)
        }
    }
}
