// HydraTextSelection.swift — page-text selection on HydraDOM pages (a browser app, 2026-12-26).
//
// Mobile Safari: a long press on text selects the word under the finger, with two handles that drag the ends across
// text runs and boxes, and an edit menu (Copy, Look Up, Translate, Share). The page sees it: `selectionchange` at the
// document, `getSelection()` / `document.getSelection()` answer the range. Script selections (`addRange`,
// `setBaseAndExtent`, `selectAllChildren` …) show as a highlight too. the browser app's UIKit renderer has none of this
// (tap recognizers only, `isSelectable = false`), so it is built here, on the display list:
//
// - The builder tags every painted glyph run with its characters (`HydraGlyphRun.text`: the text node, its formatter
//   text's piece and each glyph's character; `InlineTextSource` carries them through the painter's pieces) and hands
//   the text nodes over (`Output.textNodes`). Main never reads the tree for a selection: it indexes the shown list's
//   runs (lazily, at the first long press after a new list) with the hit regions' scroller / sticky / fixed /
//   transform context.
// - Selection ends are (text node, offset in its formatter text): they survive a new list; a run order (paint order of
//   the list, which is document order inside a layer) extends a selection across runs and boxes. `user-select: none`
//   text is never a start and is skipped by the highlight and the copied text.
// - The highlight and the handles are an overlay view where the native text editor goes (over the stationary Metal
//   view), so a drag repaints no list: the Hydra list stays the page's paint, the overlay is the UI layer above it.
// - The page: `HydraPageSelection` (page thread) maps the ends to DOM offsets (white-space collapsing undone by
//   `HydraTextOffsets`), sets the document's Selection through its own `setBaseAndExtent`, and queues a trusted
//   `selectionchange`. Selection's mutators are wrapped (native functions, `[native code]`) so a script selection
//   comes back to main as a highlight and also fires `selectionchange`.
//
// `HYDRADOM_TEXT_SELECTION_LEGACY=1` = none of it (old: a long press did nothing, `getSelection()` stayed empty).
// `HYDRADOM_SELECTION_DEBUG=1` prints `[HydraSelection]` lines. `HYDRADOM_TEST_SELECT=<x>,<y>[,<x2>,<y2>]` (+
// `HYDRADOM_TEST_SELECT_DELAY`, 8 s): a scripted long press at viewport point x,y (and a drag of the end handle to
// x2,y2), printing the selected text and the page's `getSelection().toString()`.

#if canImport(UIKit) && !os(watchOS)
import UIKit
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// Item offsets (the painter's collapsed / transformed text) <-> DOM offsets (the text node's data).
nonisolated enum HydraTextOffsets {
    @inline(__always) static func isSpace(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C }
    @inline(__always) private static func fold(_ c: UInt16) -> UInt16 { (c >= 0x41 && c <= 0x5A) ? c + 0x20 : c }

    /// Walks the formatter text `item` against the node's data `raw` (collapsed white space, removed soft hyphens,
    /// case changes) until `stop(i, j)`; returns the pair reached.
    private static func walk(_ raw: [UInt16], _ item: [UInt16], stop: (Int, Int) -> Bool) -> (Int, Int) {
        var i = 0, j = 0
        while i < item.count && j < raw.count {
            if stop(i, j) { return (i, j) }
            let a = item[i], b = raw[j]
            if a == b || (isSpace(a) && isSpace(b)) || fold(a) == fold(b) {
                i += 1; j += 1
                if isSpace(a) {   // the rest of a collapsed run of white space
                    while j < raw.count, isSpace(raw[j]), !(i < item.count && isSpace(item[i])) { j += 1 }
                }
                continue
            }
            if isSpace(b) || b == 0xAD { j += 1; continue }   // dropped white space, removed soft hyphen
            if a == 0xAD || a == 0x2010 { i += 1; continue }   // a hyphen the formatter inserted
            i += 1; j += 1                                      // a transformed character
        }
        return (i, j)
    }

    static func domOffset(raw: String, item: String, itemOffset: Int) -> Int {
        let r = Array(raw.utf16), t = Array(item.utf16)
        let target = max(0, min(itemOffset, t.count))
        let (i, j) = walk(r, t) { i, _ in i >= target }
        return min(r.count, j + max(0, target - i))
    }

    static func itemOffset(raw: String, item: String, domOffset: Int) -> Int {
        let r = Array(raw.utf16), t = Array(item.utf16)
        let target = max(0, min(domOffset, r.count))
        let (i, _) = walk(r, t) { _, j in j >= target }
        return min(t.count, i)
    }
}

@MainActor
final class HydraTextSelection: NSObject, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
    nonisolated static var legacy: Bool { InlineTextSource.legacy }
    nonisolated static let debug = ProcessInfo.processInfo.environment["HYDRADOM_SELECTION_DEBUG"] == "1"
    nonisolated static func log(_ s: @autoclosure () -> String) { if debug { print("[HydraSelection] " + s()) } }

    /// One end: a text node (id string) and an offset in its formatter text.
    struct End: Equatable { var node: String; var offset: Int }
    /// What the page is told: each end's node, formatter offset and formatter text (`HydraTextOffsets` maps it).
    struct PageEnd { let node: HNode; let offset: Int; let itemText: String }

    private struct Run {
        let text: HydraGlyphText
        let origin: CGPoint
        /// Glyph pen x, document coordinates.
        let xs: [CGFloat]
        let fixed: Bool
        let scrollers: [String]
        let sticky: [HydraSticky]
        let transform: CGAffineTransform?
        var length: Int { text.chars.utf16.count }
        var start: Int { Int(text.start) }
        var left: CGFloat { xs.first ?? origin.x }
        var right: CGFloat { left + CGFloat(text.width) }
        var staticRect: CGRect {
            CGRect(x: left, y: origin.y - CGFloat(text.ascent), width: max(1, right - left),
                   height: CGFloat(text.ascent + text.descent))
        }
        /// x of the boundary before character `c` (0...length).
        func caretX(_ c: Int) -> CGFloat {
            if c <= 0 { return left }
            if c >= length { return right }
            var best: Int? = nil
            for (g, idx) in text.indices.enumerated() where Int(idx) <= c {
                if Int(idx) == c { return xs[g] }
                if best.map({ text.indices[$0] < idx }) ?? true { best = g }
            }
            guard let g = best else { return left }
            // Inside a ligature / cluster: share its advance between its characters.
            let gx = xs[g]
            let next = g + 1 < xs.count ? xs[g + 1] : right
            let first = Int(text.indices[g])
            let last = g + 1 < text.indices.count ? Int(text.indices[g + 1]) : length
            guard last > first else { return gx }
            return gx + (next - gx) * CGFloat(c - first) / CGFloat(last - first)
        }
    }

    weak var view: HydraRenderView?
    /// The page's side (stream hosts set it): the new selection, or nil = none. Not called for script selections.
    var onPageSelection: ((PageEnd, PageEnd) -> Void)?
    var onPageSelectionCleared: (() -> Void)?

    private var runs: [Run] = []
    private var runsGeneration = -1
    private var runsByNode: [String: [Int]] = [:]
    private(set) var anchor: End?
    private(set) var focus: End?
    /// The user's selection (handles, edit menu); false = a script's (highlight only).
    private var userOwned = false
    private var longPress: UILongPressGestureRecognizer?
    private var overlay: HydraSelectionOverlay?
    private var editMenu: UIEditMenuInteraction?
    private var swallowUntil: CFTimeInterval = 0

    init(view: HydraRenderView) { self.view = view }

    var hasSelection: Bool { anchor != nil && focus != nil }
    /// A tap recognized right after a long press / handle drag ends is not a page tap.
    var swallowsTap: Bool { CACurrentMediaTime() < swallowUntil }

    // MARK: Install

    func install(on shell: UIView, tap: UITapGestureRecognizer) {
        guard !Self.legacy else { return }
        let lp = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        lp.minimumPressDuration = 0.5
        lp.delegate = self
        lp.cancelsTouchesInView = false
        shell.addGestureRecognizer(lp)
        longPress = lp
        Self.log("installed (long press selects text)")
        scheduleTest()
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === longPress, let view else { return true }
        let p = g.location(in: view)
        if view.overlayHitIsLinkOrEditable(at: p) { return false }   // links and fields keep their own long press
        return position(at: p, selectableOnly: true) != nil
    }

    // MARK: List / scroll / tap

    func listDidChange() {
        guard !Self.legacy else { return }
        runsGeneration = -1
        guard hasSelection else { return }
        ensureRuns()
        guard let a = anchor, let f = focus, runIndex(for: a) != nil, runIndex(for: f) != nil else {
            Self.log("selection's text left the list: cleared")
            clear(notifyPage: true)
            return
        }
        redraw()
    }

    func viewDidScroll() {
        guard hasSelection else { return }
        redraw()
        if userOwned { hideMenu() }
    }

    func viewWasTapped() {
        guard hasSelection, !swallowsTap else { return }
        Self.log("tap: selection cleared")
        clear(notifyPage: true)
    }

    // MARK: Index

    private func ensureRuns() {
        guard let view, runsGeneration != view.overlayListGeneration else { return }
        runsGeneration = view.overlayListGeneration
        runs.removeAll(keepingCapacity: true)
        runsByNode.removeAll(keepingCapacity: true)
        guard let list = view.overlayList else { return }
        let t0 = CACurrentMediaTime()
        var fixedDepth = 0
        var layers: [(fixed: Bool, sticky: Bool)] = []
        var scrollers: [String] = []
        var stickies: [HydraSticky] = []
        var transforms: [CGAffineTransform] = []
        for c in list.commands {
            switch c {
            case .beginLayer(let l):
                let f = l.fixed == true
                layers.append((f, l.sticky != nil))
                let outer = transforms.last ?? .identity
                if let t = l.transform, !t.isIdentity, t.isAffine { transforms.append(t.affine.concatenating(outer)) }
                else { transforms.append(outer) }
                if f { fixedDepth += 1 }
                if let st = l.sticky { stickies.append(st) }
            case .endLayer:
                _ = transforms.popLast()
                if let top = layers.popLast() {
                    if top.fixed { fixedDepth -= 1 }
                    if top.sticky { _ = stickies.popLast() }
                }
            case .beginScroller(let s): scrollers.append(s.nodeID)
            case .endScroller: _ = scrollers.popLast()
            case .glyphRun(let g):
                guard let text = g.text, !text.indices.isEmpty, text.indices.count * 2 <= g.positions.count else { continue }
                let o = g.origin.cg
                var xs: [CGFloat] = []
                xs.reserveCapacity(text.indices.count)
                for k in 0..<text.indices.count { xs.append(o.x + CGFloat(g.positions[2 * k])) }
                let t = transforms.last
                runsByNode[text.node, default: []].append(runs.count)
                runs.append(Run(text: text, origin: o, xs: xs, fixed: fixedDepth > 0, scrollers: scrollers,
                                sticky: stickies, transform: (t?.isIdentity ?? true) ? nil : t))
            default: break
            }
        }
        Self.log(String(format: "indexed %d text runs of %d commands in %.1f ms", runs.count, list.commands.count,
                        (CACurrentMediaTime() - t0) * 1000))
    }

    /// A rect of a run (document coordinates) where it is now: transforms, scrollers, sticky layers, fixed.
    private func live(_ r: Run, _ rect: CGRect) -> CGRect {
        guard let view else { return rect }
        var rect = rect
        if let t = r.transform { rect = rect.applying(t) }
        let offset = view.overlayDocumentOffset
        for id in r.scrollers {
            if let o = view.overlayScrollerOffset(id) { rect = rect.offsetBy(dx: -o.x, dy: -o.y) }
        }
        for st in r.sticky {
            let scroll = st.scrollerID.map { view.overlayScrollerOffset($0) ?? .zero } ?? offset
            let t = st.translation(scroll: scroll)
            rect = rect.offsetBy(dx: t.width, dy: t.height)
        }
        if r.fixed { rect = rect.offsetBy(dx: offset.x, dy: offset.y) }
        return rect
    }

    /// The run and character boundary nearest `p` (document coordinates).
    private func position(at p: CGPoint, selectableOnly: Bool, slop: CGFloat = 6) -> (run: Int, offset: Int)? {
        ensureRuns()
        var best: (run: Int, d: CGFloat)? = nil
        for (k, r) in runs.enumerated() {
            if selectableOnly, r.text.selectable == false { continue }
            let rect = live(r, r.staticRect)
            let dy = p.y < rect.minY ? rect.minY - p.y : (p.y > rect.maxY ? p.y - rect.maxY : 0)
            guard dy <= slop else { continue }
            let dx = p.x < rect.minX ? rect.minX - p.x : (p.x > rect.maxX ? p.x - rect.maxX : 0)
            guard dx <= max(slop, selectableOnly ? slop : 400) else { continue }
            let d = dy * 4 + dx
            // Topmost (later in paint order) wins a tie.
            if best == nil || d <= best!.d { best = (k, d) }
        }
        guard let b = best else { return nil }
        let r = runs[b.run]
        // The run's local x of `p` (undo its live movement).
        let shift = live(r, r.staticRect).minX - r.staticRect.minX
        let x = p.x - shift
        var bestC = 0
        var bestD = CGFloat.greatestFiniteMagnitude
        for c in 0...r.length {
            let d = abs(r.caretX(c) - x)
            if d < bestD { bestD = d; bestC = c }
        }
        return (b.run, bestC)
    }

    private func runIndex(for e: End) -> Int? {
        guard let list = runsByNode[e.node] else { return nil }
        var fallback: Int? = nil
        for k in list {
            let r = runs[k]
            if e.offset >= r.start && e.offset <= r.start + r.length { return k }
            if e.offset > r.start + r.length { fallback = k }
        }
        return fallback ?? list.first
    }

    private func end(run k: Int, offset c: Int) -> End {
        End(node: runs[k].text.node, offset: runs[k].start + c)
    }

    /// The ordered ends: (run, char in run) of the start and the end.
    private func orderedEnds() -> ((Int, Int), (Int, Int))? {
        guard let a = anchor, let f = focus, let ka = runIndex(for: a), let kf = runIndex(for: f) else { return nil }
        let pa = (ka, max(0, min(runs[ka].length, a.offset - runs[ka].start)))
        let pf = (kf, max(0, min(runs[kf].length, f.offset - runs[kf].start)))
        return (pa.0, pa.1) <= (pf.0, pf.1) ? (pa, pf) : (pf, pa)
    }

    // MARK: Gestures

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard let view else { return }
        switch g.state {
        case .began:
            let p = g.location(in: view)
            guard let hit = position(at: p, selectableOnly: true) else { return }
            selectWord(run: hit.run, offset: hit.offset)
            UISelectionFeedbackGenerator().selectionChanged()
        case .changed:
            // Safari: keep the finger down and drag to grow the word selection.
            let p = g.location(in: view)
            guard let hit = position(at: p, selectableOnly: false), let a = anchor else { return }
            let e = end(run: hit.run, offset: hit.offset)
            if e != focus, e != a { focus = e; redraw() }
        case .ended:
            swallowUntil = CACurrentMediaTime() + 0.35
            selectionSettled()
        case .cancelled, .failed:
            if hasSelection { selectionSettled() }
        default: break
        }
    }

    private func selectWord(run k: Int, offset c: Int) {
        let r = runs[k]
        let ns = r.text.chars as NSString
        var range = NSRange(location: max(0, min(c, ns.length)), length: 0)
        if ns.length > 0 {
            let at = min(max(0, c), ns.length - 1)
            let tok = CFStringTokenizerCreate(nil, ns, CFRange(location: 0, length: ns.length),
                                              kCFStringTokenizerUnitWordBoundary, nil)
            _ = CFStringTokenizerGoToTokenAtIndex(tok, at)
            var tr = CFStringTokenizerGetCurrentTokenRange(tok)
            // On white space / punctuation: the word before, as Safari picks the nearest word.
            if tr.location == kCFNotFound || Self.isBlank(ns.substring(with: NSRange(location: tr.location, length: tr.length))),
               at > 0 {
                _ = CFStringTokenizerGoToTokenAtIndex(tok, at - 1)
                tr = CFStringTokenizerGetCurrentTokenRange(tok)
            }
            if tr.location != kCFNotFound, tr.length > 0 { range = NSRange(location: tr.location, length: tr.length) }
            else { range = NSRange(location: at, length: 1) }
        }
        anchor = End(node: r.text.node, offset: r.start + range.location)
        focus = End(node: r.text.node, offset: r.start + NSMaxRange(range))
        userOwned = true
        Self.log("long press selects \(selectedText().debugDescription)")
        redraw()
    }

    private static func isBlank(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.punctuationCharacters.contains($0) }
    }

    /// A handle dragged to `p` (overlay coordinates): moves that end.
    fileprivate func dragHandle(start: Bool, to p: CGPoint, ended: Bool) {
        guard let view, let overlay, let ends = orderedEnds() else { return }
        hideMenu()
        let doc = overlay.convert(p, to: view)
        if let hit = position(at: doc, selectableOnly: false, slop: 40) {
            let moved = end(run: hit.run, offset: hit.offset)
            let other = start ? end(run: ends.1.0, offset: ends.1.1) : end(run: ends.0.0, offset: ends.0.1)
            // Never collapse: the dragged end stops one character short of the other.
            if moved != other {
                anchor = other
                focus = moved
                redraw()
            }
        }
        if ended {
            swallowUntil = CACurrentMediaTime() + 0.35
            // Keep the anchor at the start and the focus at the end again (handles follow the ends).
            if let e = orderedEnds() {
                anchor = end(run: e.0.0, offset: e.0.1)
                focus = end(run: e.1.0, offset: e.1.1)
            }
            selectionSettled()
        }
    }

    private func selectionSettled() {
        guard hasSelection else { return }
        sendToPage()
        if userOwned { showMenu() }
    }

    // MARK: Text

    /// The selected text, as the runs show it (Safari copies the rendered text).
    func selectedText() -> String {
        guard let ((ka, ca), (kb, cb)) = orderedEnds() else { return "" }
        var out = ""
        var prev: Run? = nil
        for k in ka...kb {
            let r = runs[k]
            if r.text.selectable == false { continue }
            let s = k == ka ? ca : 0
            let e = k == kb ? cb : r.length
            guard e > s else { continue }
            if let p = prev {
                let contiguous = p.text.node == r.text.node && p.start + p.length == r.start
                let sameLine = abs(p.origin.y - r.origin.y) < 2
                if !contiguous && !sameLine {
                    let gap = r.origin.y - p.origin.y
                    let lineH = CGFloat(p.text.ascent + p.text.descent)
                    if gap > lineH * 1.6 || p.text.node != r.text.node && gap > lineH * 1.2 {
                        out += "\n"
                    } else if let last = out.utf16.last, !HydraTextOffsets.isSpace(last) {
                        out += " "
                    }
                }
            }
            let ns = r.text.chars as NSString
            out += ns.substring(with: NSRange(location: s, length: e - s))
            prev = r
        }
        return out
    }

    /// The node's formatter text, as far as the list's runs show it (gaps as spaces).
    func itemText(of node: String) -> String {
        ensureRuns()
        guard let list = runsByNode[node] else { return "" }
        var units: [UInt16] = []
        for k in list {
            let r = runs[k]
            let chars = Array(r.text.chars.utf16)
            if units.count < r.start + chars.count {
                units.append(contentsOf: [UInt16](repeating: 0x20, count: r.start + chars.count - units.count))
            }
            for (i, u) in chars.enumerated() { units[r.start + i] = u }
        }
        return String(utf16CodeUnits: units, count: units.count)
    }

    // MARK: Paint

    private func redraw() {
        guard let view, let ends = orderedEnds() else { overlay?.clear(); return }
        let place = view.overlayPlacement
        let o = overlay ?? makeOverlay()
        if o.superview !== place.container {
            o.removeFromSuperview()
            if let above = place.above { place.container.insertSubview(o, aboveSubview: above) } else { place.container.addSubview(o) }
        }
        if o.frame != place.clip { o.frame = place.clip }
        let ((ka, ca), (kb, cb)) = ends
        var rects: [CGRect] = []
        for k in ka...kb {
            let r = runs[k]
            if r.text.selectable == false { continue }
            let s = k == ka ? ca : 0
            let e = k == kb ? cb : r.length
            guard e > s || ka == kb else { continue }
            let x0 = r.caretX(s), x1 = r.caretX(e)
            let base = r.staticRect
            let doc = live(r, CGRect(x: min(x0, x1), y: base.minY, width: max(1, abs(x1 - x0)), height: base.height))
            rects.append(view.convert(doc, to: o))
        }
        // Merge rects on one line (a line of several runs is one band, as Safari draws it).
        var merged: [CGRect] = []
        for r in rects {
            if let last = merged.last, abs(last.midY - r.midY) < 2, abs(last.height - r.height) < 4, r.minX - last.maxX < 6 {
                merged[merged.count - 1] = last.union(r)
            } else {
                merged.append(r)
            }
        }
        let startRect = rects.first ?? .zero
        let endRect = rects.last ?? .zero
        o.show(rects: merged, start: startRect, end: endRect, handles: userOwned)
    }

    private func makeOverlay() -> HydraSelectionOverlay {
        let o = HydraSelectionOverlay(owner: self)
        overlay = o
        let menu = UIEditMenuInteraction(delegate: self)
        o.addInteraction(menu)
        editMenu = menu
        return o
    }

    // MARK: Edit menu

    private func showMenu() {
        guard let overlay, let editMenu, overlay.window != nil else { return }
        let r = overlay.selectionBounds
        guard !r.isNull, !r.isEmpty else { return }
        let config = UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: r.midX, y: r.minY))
        config.preferredArrowDirection = .automatic
        editMenu.presentEditMenu(with: config)
    }

    private func hideMenu() { editMenu?.dismissMenu() }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        overlay?.selectionBounds ?? .null
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        let text = selectedText()
        guard !text.isEmpty else { return nil }
        var items: [UIMenuElement] = [
            UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                UIPasteboard.general.string = text
                Self.log("copy \(text.count) characters")
                self?.clear(notifyPage: false, keepPage: true)
            },
            UIAction(title: String(localized: "Look Up"), image: UIImage(systemName: "character.book.closed")) { [weak self] _ in
                self?.present(UIReferenceLibraryViewController(term: text))
            },
        ]
        #if canImport(Translation)
        items.append(UIAction(title: String(localized: "Translate"), image: UIImage(systemName: "translate")) { [weak self] _ in
            let host = UIHostingController(rootView: HydraTranslateSheet(text: text))
            host.view.backgroundColor = .clear
            host.modalPresentationStyle = .overFullScreen
            self?.present(host, animated: false)
        })
        #endif
        items.append(UIAction(title: String(localized: "Share…"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
            guard let self, let overlay = self.overlay else { return }
            let share = UIActivityViewController(activityItems: [text], applicationActivities: nil)
            share.popoverPresentationController?.sourceView = overlay
            share.popoverPresentationController?.sourceRect = overlay.selectionBounds
            self.present(share)
        })
        return UIMenu(children: items)
    }

    private func present(_ vc: UIViewController, animated: Bool = true) {
        guard var top = view?.window?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        top.present(vc, animated: animated)
    }

    // MARK: State

    /// Clears the selection (`notifyPage`: the page's Selection is emptied too).
    func clear(notifyPage: Bool, keepPage: Bool = false) {
        let had = hasSelection
        anchor = nil
        focus = nil
        userOwned = false
        hideMenu()
        overlay?.clear()
        if had, notifyPage, !keepPage { onPageSelectionCleared?() }
    }

    private func sendToPage() {
        guard let view, let a = anchor, let f = focus, let onPageSelection,
              let na = view.textNodes[a.node], let nf = view.textNodes[f.node] else { return }
        let ta = itemText(of: a.node)
        let tf = a.node == f.node ? ta : itemText(of: f.node)
        onPageSelection(PageEnd(node: na, offset: a.offset, itemText: ta), PageEnd(node: nf, offset: f.offset, itemText: tf))
    }

    /// The page's own selection (a script's `addRange` …), as (text node id, DOM offset, node data) per end; nil =
    /// none. Shown as a highlight; a user selection the page replaced loses its handles.
    func showPageSelection(anchor a: (node: String, offset: Int, raw: String)?, focus f: (node: String, offset: Int, raw: String)?) {
        guard !Self.legacy else { return }
        guard let a, let f else {
            if hasSelection { Self.log("page emptied the selection"); clear(notifyPage: false) }
            return
        }
        ensureRuns()
        let ea = End(node: a.node, offset: HydraTextOffsets.itemOffset(raw: a.raw, item: itemText(of: a.node), domOffset: a.offset))
        let ef = End(node: f.node, offset: HydraTextOffsets.itemOffset(raw: f.raw, item: itemText(of: f.node), domOffset: f.offset))
        guard runIndex(for: ea) != nil, runIndex(for: ef) != nil else {
            Self.log("page selection is not painted (no runs for its text)")
            clear(notifyPage: false)
            return
        }
        if ea == anchor && ef == focus { return }
        anchor = ea
        focus = ef
        userOwned = false
        hideMenu()
        Self.log("page selects \(selectedText().debugDescription)")
        redraw()
    }

    // MARK: Test

    private func scheduleTest() {
        guard let spec = ProcessInfo.processInfo.environment["HYDRADOM_TEST_SELECT"] else { return }
        let v = spec.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard v.count >= 2 else { return }
        let delay = ProcessInfo.processInfo.environment["HYDRADOM_TEST_SELECT_DELAY"].flatMap(Double.init) ?? 8
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let view = self.view else { return }
            let o = view.overlayDocumentOffset
            let p = CGPoint(x: v[0] + o.x, y: v[1] + o.y)
            guard let hit = self.position(at: p, selectableOnly: true) else {
                print("[HydraSelection] test: no selectable text at \(v[0]),\(v[1]) (doc \(p))")
                for r in self.runs.prefix(12) {
                    print("[HydraSelection]   run \(r.text.chars.debugDescription) rect=\(self.live(r, r.staticRect)) selectable=\(r.text.selectable ?? true)")
                }
                return
            }
            self.selectWord(run: hit.run, offset: hit.offset)
            if v.count >= 4, let overlay = self.overlay {
                let q = view.convert(CGPoint(x: v[2] + o.x, y: v[3] + o.y), to: overlay)
                self.dragHandle(start: false, to: q, ended: true)
            } else {
                self.selectionSettled()
            }
            print("[HydraSelection] test selected \(self.selectedText().debugDescription) rects=\(self.overlay?.rectCount ?? 0)")
        }
    }
}

// MARK: - Overlay (highlight + handles)

@MainActor
final class HydraSelectionOverlay: UIView {
    private weak var owner: HydraTextSelection?
    private let shape = CAShapeLayer()
    private let startHandle = HydraSelectionHandle(start: true)
    private let endHandle = HydraSelectionHandle(start: false)
    private(set) var selectionBounds: CGRect = .null
    private(set) var rectCount = 0

    init(owner: HydraTextSelection) {
        self.owner = owner
        super.init(frame: .zero)
        backgroundColor = .clear
        clipsToBounds = true
        layer.zPosition = 1_000_001.5
        shape.fillColor = UIColor.tintColor.withAlphaComponent(0.25).cgColor
        layer.addSublayer(shape)
        for h in [startHandle, endHandle] {
            addSubview(h)
            h.isHidden = true
            h.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(rects: [CGRect], start: CGRect, end: CGRect, handles: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = CGMutablePath()
        for r in rects { path.addRect(r) }
        shape.path = path
        shape.frame = bounds
        CATransaction.commit()
        rectCount = rects.count
        selectionBounds = rects.reduce(CGRect.null) { $0.union($1) }
        startHandle.isHidden = !handles || start.isEmpty
        endHandle.isHidden = !handles || end.isEmpty
        if handles {
            startHandle.place(caret: CGRect(x: start.minX - 1, y: start.minY, width: 2, height: start.height))
            endHandle.place(caret: CGRect(x: end.maxX - 1, y: end.minY, width: 2, height: end.height))
        }
        isHidden = false
    }

    func clear() {
        shape.path = nil
        selectionBounds = .null
        rectCount = 0
        startHandle.isHidden = true
        endHandle.isHidden = true
        isHidden = true
    }

    /// Touches go through except on a handle.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for h in [endHandle, startHandle] where !h.isHidden {
            if h.frame.insetBy(dx: -12, dy: -12).contains(point) { return h }
        }
        return nil
    }

    @objc private func drag(_ g: UIPanGestureRecognizer) {
        guard let h = g.view as? HydraSelectionHandle else { return }
        // The finger holds the knob; the caret it moves is the line's middle.
        var p = g.location(in: self)
        p.y += h.isStart ? h.caretHeight / 2 + 10 : -(h.caretHeight / 2 + 10)
        switch g.state {
        case .changed: owner?.dragHandle(start: h.isStart, to: p, ended: false)
        case .ended, .cancelled: owner?.dragHandle(start: h.isStart, to: p, ended: true)
        default: break
        }
    }
}

/// A selection handle: the caret bar and its knob (above the start, below the end), as UIKit's text handles.
@MainActor
final class HydraSelectionHandle: UIView {
    let isStart: Bool
    private let bar = UIView()
    private let knob = UIView()
    private(set) var caretHeight: CGFloat = 0
    init(start: Bool) {
        isStart = start
        super.init(frame: .zero)
        backgroundColor = .clear
        for v in [bar, knob] { v.backgroundColor = .tintColor; v.isUserInteractionEnabled = false; addSubview(v) }
        knob.layer.cornerRadius = 5
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func place(caret: CGRect) {
        caretHeight = caret.height
        let k: CGFloat = 10
        let frame = CGRect(x: caret.midX - 12, y: caret.minY - (isStart ? k + 2 : 0), width: 24, height: caret.height + k + 2)
        self.frame = frame
        bar.frame = CGRect(x: 11, y: isStart ? k : 0, width: 2, height: caret.height + 2)
        knob.frame = CGRect(x: 7, y: isStart ? 0 : caret.height + 2, width: k, height: k)
    }
}

#if canImport(Translation)
/// The system translation sheet over a clear host (UIKit has no direct API for it).
struct HydraTranslateSheet: View {
    let text: String
    @State private var shown = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Color.clear
            .translationPresentation(isPresented: $shown, text: text)
            .onAppear { shown = true }
            .onChange(of: shown) { _, now in if !now { dismiss() } }
    }
}
#endif

// MARK: - The page's side (Just): Selection follows the user, script selections come back

import Just

nonisolated enum HydraPageSelection {
    /// One end of the page's selection: a text node, a DOM offset and the node's data.
    struct PageEnd { let node: HNode; let offset: Int; let raw: String }
    private static let mutators: [String] = [
        "addRange", "removeRange", "removeAllRanges", "empty", "collapse", "setPosition", "collapseToStart",
        "collapseToEnd", "extend", "setBaseAndExtent", "selectAllChildren", "deleteFromDocument",
    ]
    /// Set while the host itself writes the selection (the page thread runs one task at a time).
    nonisolated(unsafe) private static var hostWriting = false

    /// Page thread, once per page: wraps Selection's mutators and queues `selectionchange`; `report` gets a script's
    /// selection (text node, DOM offset, node data per end; nil = none) for main.
    static func install(_ page: JustPageHost,
                        report: @escaping (PageEnd?, PageEnd?) -> Void) {
        guard !HydraTextSelection.legacy, let ctx = page.context else { return }
        let ctor = ctx.get(ctx.global, "Selection")
        defer { ctx.release(ctor) }
        guard ctor.isObject else { return }
        let proto = ctx.get(ctor, "prototype")
        defer { ctx.release(proto) }
        guard proto.isObject else { return }
        final class Pending { var on = false }
        let pending = Pending()
        // One `selectionchange` per task that changed the selection (HTML: queued, not fired inside the call).
        let fire = ctx.makeFunction(name: "", length: 0) { [weak page] c, _, _ in
            pending.on = false
            guard let page, page.isOpen else { return .undefined }
            let doc = c.get(c.global, "document")
            defer { c.release(doc) }
            if let host = c.hostNode(doc) {
                _ = c.dispatchHostEvent(JustHostEvent(.event, "selectionchange"), target: host)
                HydraTextSelection.logOffMain("selectionchange dispatched")
            }
            return .undefined
        }
        let fireKept = ctx.retain(fire)
        ctx.release(fire)
        func changed(_ c: JustContext, fromHost: Bool) {
            if !fromHost { let r = read(c); report(r.0, r.1) }
            guard !pending.on else { return }
            pending.on = true
            let st = c.get(c.global, "setTimeout")
            defer { c.release(st) }
            if c.isCallable(st) {
                let r = c.call(st, this: c.global, args: [fireKept, c.number(0)])
                if r.isException { c.release(c.takeException()); pending.on = false } else { c.release(r) }
            } else {
                pending.on = false
            }
        }
        for name in mutators {
            let orig = ctx.get(proto, name)
            guard ctx.isCallable(orig) else { ctx.release(orig); continue }
            let lenV = ctx.get(orig, "length")
            let length = Int(ctx.toInt32(lenV) ?? 0)
            ctx.release(lenV)
            let kept = orig   // owned: lives as long as the wrapper (the realm)
            let wrapper = ctx.makeFunction(name: name, length: length) { c, this, args in
                let r = c.call(kept, this: this, args: Array(args))
                if r.isException { return r }
                changed(c, fromHost: hostWriting)
                return r
            }
            ctx.define(proto, name, wrapper, attributes: .all)
        }
        HydraTextSelection.logOffMain("page Selection wrapped (\(mutators.count) mutators)")
    }

    /// The document selection's ends, text nodes only (an element boundary moves into its text).
    private static func read(_ c: JustContext) -> (PageEnd?, PageEnd?) {
        let gs = c.get(c.global, "getSelection")
        defer { c.release(gs) }
        guard c.isCallable(gs) else { return (nil, nil) }
        let sel = c.call(gs, this: c.global, args: [])
        defer { c.release(sel) }
        guard sel.isObject else { if sel.isException { _ = c.takeException() }; return (nil, nil) }
        func end(_ nodeKey: String, _ offsetKey: String, forward: Bool) -> PageEnd? {
            let nv = c.get(sel, nodeKey)
            defer { c.release(nv) }
            let ov = c.get(sel, offsetKey)
            defer { c.release(ov) }
            guard let host = c.hostNode(nv), let node = hnode(host: host) else { return nil }
            return textBoundary(node, offset: Int(c.toInt32(ov) ?? 0), forward: forward)
        }
        let rc = c.get(sel, "rangeCount")
        let count = c.toInt32(rc) ?? 0
        c.release(rc)
        guard count > 0 else { return (nil, nil) }
        let collapsedV = c.get(sel, "isCollapsed")
        let collapsed = c.toBool(collapsedV)
        c.release(collapsedV)
        if collapsed { return (nil, nil) }   // a caret paints nothing outside an editor
        return (end("anchorNode", "anchorOffset", forward: true), end("focusNode", "focusOffset", forward: false))
    }

    /// A boundary as (text node, offset): an element's child boundary moves to the text after it (`forward`) or
    /// before it.
    private static func textBoundary(_ node: HNode, offset: Int, forward: Bool) -> PageEnd? {
        if node.nodeType == .text { return PageEnd(node: node, offset: offset, raw: node.textContent ?? "") }
        let kids = node.children
        func firstText(_ n: HNode, last: Bool) -> HNode? {
            var stack = [n]
            var seen = 0
            while let cur = stack.popLast(), seen < 4096 {
                seen += 1
                if cur.nodeType == .text, !(cur.textContent ?? "").isEmpty { return cur }
                let ch = cur.children
                stack.append(contentsOf: last ? ch : ch.reversed())
            }
            return nil
        }
        if forward {
            for k in max(0, offset)..<max(max(0, offset), kids.count) {
                if let t = firstText(kids[k], last: false) { return PageEnd(node: t, offset: 0, raw: t.textContent ?? "") }
            }
        } else {
            for k in stride(from: min(offset, kids.count) - 1, through: 0, by: -1) {
                if let t = firstText(kids[k], last: true) { let s = t.textContent ?? ""; return PageEnd(node: t, offset: s.utf16.count, raw: s) }
            }
        }
        return nil
    }

    /// Page thread: the user's selection becomes the document's (nil = emptied).
    static func apply(_ page: JustPageHost, anchor: HydraTextSelection.PageEnd?, focus: HydraTextSelection.PageEnd?) {
        guard let c = page.context, page.isOpen else { return }
        let gs = c.get(c.global, "getSelection")
        defer { c.release(gs) }
        guard c.isCallable(gs) else { return }
        let sel = c.call(gs, this: c.global, args: [])
        defer { c.release(sel) }
        guard sel.isObject else { if sel.isException { _ = c.takeException() }; return }
        hostWriting = true
        defer { hostWriting = false }
        if let anchor, let focus {
            let ao = HydraTextOffsets.domOffset(raw: anchor.node.textContent ?? "", item: anchor.itemText, itemOffset: anchor.offset)
            let fo = HydraTextOffsets.domOffset(raw: focus.node.textContent ?? "", item: focus.itemText, itemOffset: focus.offset)
            let an = c.wrap(anchor.node.host), fn = c.wrap(focus.node.host)
            defer { c.release(an); c.release(fn) }
            let m = c.get(sel, "setBaseAndExtent")
            defer { c.release(m) }
            let r = c.call(m, this: sel, args: [an, c.number(ao), fn, c.number(fo)])
            if r.isException {
                let e = c.takeException()
                HydraTextSelection.logOffMain("setBaseAndExtent threw \(c.errorText(e) ?? "?")")
                c.release(e)
            } else { c.release(r) }
            let ts = c.get(sel, "toString")
            let sv = c.call(ts, this: sel, args: [])
            HydraTextSelection.logOffMain("page selection now \((c.string(of: sv) ?? "").debugDescription) (DOM \(ao)..\(fo))")
            c.release(ts); c.release(sv)
        } else {
            let m = c.get(sel, "removeAllRanges")
            defer { c.release(m) }
            let r = c.call(m, this: sel, args: [])
            if r.isException { c.release(c.takeException()) } else { c.release(r) }
            HydraTextSelection.logOffMain("page selection emptied")
        }
        if c.owner.isIdle { page.finishHostTask() }
    }

    /// Page thread, after the runtime exists (HydraStreamPage's script setup): script selections reach `view()`.
    static func installStream(_ page: JustPageHost, view: @escaping @MainActor () -> HydraRenderView?) {
        install(page) { a, f in
            let ends = UncheckedSend((a.map { ($0.node.id.uuidString, $0.offset, $0.raw) },
                                      f.map { ($0.node.id.uuidString, $0.offset, $0.raw) }))
            HostHop.toMain {
                view()?.textSelection.showPageSelection(
                    anchor: ends.value.0.map { (node: $0.0, offset: $0.1, raw: $0.2) },
                    focus: ends.value.1.map { (node: $0.0, offset: $0.1, raw: $0.2) })
            }
        }
    }
}

extension HydraStreamHost {
    /// The user's selection goes to the page's Selection (HydraTextSelection.swift); called at each view attach.
    func attachTextSelection(_ view: HydraRenderView) {
        guard !HydraTextSelection.legacy else { return }
        view.textSelection.onPageSelection = { [weak self] a, f in
            guard let page = self?.page, page.scriptsRunning else { return }
            let ends = UncheckedSend((a, f))
            page.core.onPage { HydraPageSelection.apply($0, anchor: ends.value.0, focus: ends.value.1) }
        }
        view.textSelection.onPageSelectionCleared = { [weak self] in
            guard let page = self?.page, page.scriptsRunning else { return }
            page.core.onPage { HydraPageSelection.apply($0, anchor: nil, focus: nil) }
        }
    }
}

extension HydraTextSelection {
    nonisolated static func logOffMain(_ s: @autoclosure () -> String) { if debug { print("[HydraSelection] " + s()) } }
}
#endif
