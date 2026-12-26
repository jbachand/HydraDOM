// HydraStreamParserRecord.swift — whether the stream's tree builder changed the tree since the layout base.
//
// The stream's tree builder inserts without mutation records, so the incremental relayout (HydraStreamRelayout.swift)
// laid out in full after any parser step since the base (`full(parser)`), and no child-list record was taken until the
// parser finished. Every `advance()` counted as a parser step, also the ones that build nothing: the step that resumes
// after a parser-blocking script at the end of `<body>` (`</body></html>` only) or the end-of-input step. On a media
// site (both bundles are parser-blocking scripts at the end of `<body>`) that made the first forced flush of React's
// hydration a 125 ms full layout.
//
// Now a step counts only when the tree's version moved across the tree builder's own `advance` (script runs between
// steps are recorded as mutations and stay outside the bracket), and a full layout taken while the parser runs also
// takes the child-list record, so the next layout can be incremental when the parser built nothing in between. the
// browser app parses the whole document before its first pass, so it has no such case.
//
// DOMNode builds keep the old rule (no tree version). `HYDRADOM_STREAM_PARSER_RECORD_LEGACY=1` = every parser step forces the next layout full, the record waits for the
// parser's end (old). `HYDRADOM_RELAYOUT_DEBUG=1` prints `[HydraRelayout] parser step built nothing` for steps that
// no longer force a full layout.

import Foundation
import Just

nonisolated enum HydraStreamParserRecord {
    static let legacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_STREAM_PARSER_RECORD_LEGACY"] == "1"
        if on { print("[HydraStream] every parser step lays out in full (HYDRADOM_STREAM_PARSER_RECORD_LEGACY=1)") }
        return on
    }()

    /// The tree's mutation version (Just's live tree; moves with every insertion, removal, text or attribute change).
    /// nil on DOMNode (no version: every step counts, as before).
    @inline(__always) static func version(_ document: HNode) -> UInt64? {
        return document.tree.version
    }
}

// MARK: - What the parser built since the base, read from the child-list record
//
// A parser step that did build something (a `<script>` element it paused at, more of `<body>`) is turned into the
// records a script insertion would have left: the parents whose child list differs from the base's record (taken at
// every full layout, and moved on by each incremental one), or whose trailing text node grew (the tree builder
// appends characters to the last text child of the insertion point), become dirty nodes of the incremental relayout.
// The walk visits the nodes the record knows (a node not in it is new, and its parent is in the answer).

extension HydraStreamParserRecord {
    /// Most parents the diff hands to the relayout; more = lay out in full (`full(parser)`).
    static let maxParents = 256

    /// Inside a read batch. The parents whose children changed since the record; nil = more than `maxParents`.
    static func changedParents(document: HNode, lists: [UUID: [UUID]], trailingText: [UUID: Int]) -> [HNode]? {
        var out: [HNode] = []
        var stack = [document]
        while let n = stack.popLast() {
            guard let old = lists[n.id] else { continue }
            let kids = n.children
            var changed = old.count != kids.count
            if !changed { for (i, k) in kids.enumerated() where old[i] != k.id { changed = true; break } }
            if !changed, let len = trailingText[n.id], let last = kids.last, last.nodeType == .text,
               (last.textContent ?? "").utf16.count != len {
                changed = true
            }
            if changed {
                out.append(n)
                if out.count > maxParents { return nil }
            }
            for c in kids where c.nodeType == .element || c.nodeType == .document { stack.append(c) }
        }
        return out
    }

    /// Inside a read batch. The length of each listed node's trailing text child (what the tree builder may grow).
    static func recordTrailingText(_ nodes: [HNode], into out: inout [UUID: Int]) {
        for n in nodes {
            if let last = n.children.last, last.nodeType == .text { out[n.id] = (last.textContent ?? "").utf16.count }
            else { out.removeValue(forKey: n.id) }
        }
    }

    /// Inside a read batch. Every element's trailing text length (taken with a full child-list record).
    static func snapshotTrailingText(_ root: HNode) -> [UUID: Int] {
        var out: [UUID: Int] = [:]
        var stack = [root]
        while let n = stack.popLast() {
            let kids = n.children
            if let last = kids.last, last.nodeType == .text { out[n.id] = (last.textContent ?? "").utf16.count }
            for c in kids where c.nodeType == .element || c.nodeType == .document { stack.append(c) }
        }
        return out
    }
}
