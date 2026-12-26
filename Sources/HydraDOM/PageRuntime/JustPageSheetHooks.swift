// JustPageSheetHooks.swift — CSSOM edits reach the renderer on Just pages.
//
// Port of `ScriptEngine`'s Just-path handlers (`ctx.styleSheetDidChange` / `ctx.adoptedStyleSheetsDidChange`,
// ScriptEngine.swift): a script's `sheet.insertRule` / `deleteRule` / `disabled` on a `<style>` element and constructed
// sheets in `adoptedStyleSheets` go to `CSSOMSheetOverrides.shared`, and the owner is reported as a mutation so the
// page re-reads its sheets. JustPageHost (stream pages, HydraPage) installed neither, so CSS-in-JS libraries that
// insert rules (emotion / styled-components in production: an empty `<style>` filled by `insertRule`) rendered
// unstyled.
//
// `HYDRADOM_JUST_SHEET_HOOKS_LEGACY=1` = not installed (old). `HYDRADOM_JUST_SHEET_HOOKS_DEBUG=1` prints `[JustSheets]` lines.

import Foundation
import Just

nonisolated extension JustPageHost {
    static let sheetHooksLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_SHEET_HOOKS_LEGACY"] == "1"
    static let sheetHooksDebug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_SHEET_HOOKS_DEBUG"] == "1"

    /// Installs the CSSOM hooks on the page realm. `mutated` is the host's mutation hook (the owner node).
    func installSheetHooks(_ ctx: JustContext, mutated: @escaping (HNode) -> Void) {
        guard !Self.sheetHooksLegacy else { return }
        let document = config.document
        ctx.styleSheetDidChange = { target, change in
            guard let node = hnode(host: target),
                  hnode(host: target.justOwnerDocument) == document else { return }
            let overrides = CSSOMSheetOverrides.shared
            switch change {
            case .replace(let rules): overrides.replace(node, baseText: node.rawTextDescendants, rules: rules)
            case .insert(let rule, let index): overrides.insert(node, rule: rule, at: index)
            case .delete(let index): overrides.delete(node, at: index)
            case .disabled(let disabled): overrides.setDisabled(node, disabled)
            case .remove: overrides.remove(node)
            }
            if Self.sheetHooksDebug { print("[JustSheets] \(change) generation=\(overrides.generation)") }
            mutated(node)
        }
        ctx.adoptedStyleSheetsDidChange = { target, changes in
            guard let root = hnode(host: target),
                  root == document || hnode(host: target.justOwnerDocument) == document else { return }
            guard CSSOMSheetOverrides.shared.setConstructedStyleSheets(changes, in: root, document: document) else { return }
            if Self.sheetHooksDebug { print("[JustSheets] adopted sheets: \(changes.count)") }
            mutated(root.shadowHost ?? root)
        }
    }
}
