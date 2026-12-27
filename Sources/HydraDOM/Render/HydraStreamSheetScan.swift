// HydraStreamSheetScan.swift — when the stream's per-render stylesheet discovery may skip its document walk.
//
// `HydraStreamPipeline.fetchNewSheets` walked the whole document on every render to find new `<link rel=stylesheet>`
// and `<style>` @imports: a third of a forced flush's time on a retail site (1 175 of 3 376 render samples), on renders
// whose mutations touched no sheet. the browser app discovers sheets from the mutation that inserts or changes them
// (`PageEngine.scheduleMutationStyleRefresh` -> the sheet collection rebuilds only on a sheet mutation); this is the
// same rule for the stream: once parsing has finished, a render whose script mutations cannot have added or changed a
// `<link>` / `<style>` (none of them is one, the child of one, or the parent of one; no inserted subtree holds one) and
// whose CSSOM override generation and base URL are unchanged skips the walk.
//
// Switches: `HYDRADOM_SHEET_SCAN_LEGACY=1` = walk on every render (old). `HYDRADOM_SHEET_SCAN_DEBUG=1` prints one
// `[SheetScan]` line per walk with its reason.

import Foundation

nonisolated enum HydraStreamSheetScan {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_SHEET_SCAN_LEGACY"] == "1"
        if on { print("[SheetScan] the stream walks the document for new sheets on every render (HYDRADOM_SHEET_SCAN_LEGACY=1)") }
        return on
    }()
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_SHEET_SCAN_DEBUG"] == "1"
    /// Past this many nodes of inserted subtrees the check gives up and walks the document.
    static let insertedBudget = 4_000

    struct State {
        var chunks = -1
        var overrides: UInt64 = .max
        var baseURL: URL?
        var scanned = false
        var finished = false
    }

    /// True when the walk can be skipped; otherwise records the inputs the walk is about to see. Runs inside the
    /// caller's read batch.
    static func canSkip(state: inout State, finished: Bool, chunks: Int, overrides: UInt64, baseURL: URL?,
                        mutated: [UUID: HNode], structural: Set<UUID>) -> Bool {
        var why = ""
        if legacy { why = "legacy" }
        else if !state.scanned { why = "first" }
        else if !finished || !state.finished || chunks != state.chunks { why = "parsing" }
        else if overrides != state.overrides { why = "cssom" }
        else if baseURL != state.baseURL { why = "base" }
        else if let n = mutated.values.first(where: { mayAddSheet($0, structural: structural) }) {
            why = "mutation " + (n.tagName ?? "#node")
        }
        if why.isEmpty { return true }
        if debug { print("[SheetScan] walk: \(why)") }
        state = State(chunks: chunks, overrides: overrides, baseURL: baseURL, scanned: true, finished: finished)
        return false
    }

    private static func isSheet(_ n: HNode) -> Bool { n.tagName == "style" || n.tagName == "link" || n.tagName == "base" }

    /// A changed node that can add or change a sheet: a `<style>` / `<link>` (an attribute or its text), the text
    /// child of one, the parent of one, or (a child-list change) a parent whose children's subtrees hold one.
    private static func mayAddSheet(_ n: HNode, structural: Set<UUID>) -> Bool {
        if isSheet(n) { return true }
        if let p = n.parent, isSheet(p) { return true }
        let kids = n.children
        if kids.contains(where: isSheet) { return true }
        guard structural.contains(n.id) else { return false }
        // An insertion reports the parent: look inside the children's subtrees (bounded).
        var stack = kids.filter { $0.nodeType == .element }
        var visited = 0
        while let x = stack.popLast() {
            visited += 1
            if visited > insertedBudget { return true }
            if isSheet(x) { return true }
            for c in x.children where c.nodeType == .element { stack.append(c) }
        }
        return false
    }
}
