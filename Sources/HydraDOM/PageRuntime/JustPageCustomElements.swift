// JustPageCustomElements.swift — `:defined` on Just pages.
//
// The renderer matches selectors on its own tree, which holds no custom element state: `:defined` reads the set
// `HNode.definedCustomElements` (Engine/CSSSelector.swift `matchesDefined`; on Just's tree also the live tree's
// interaction state). JeffJS pages fill it from `customElements.define` (`__rnCEDefined`, JeffJSDOMBridge+Shadow.swift);
// Just pages never did, so every hyphenated element stayed `:not(:defined)` for the life of the page: a common
// "hide until upgraded" rule (`x-card:not(:defined) { visibility: hidden }`) hid upgraded components for good (a
// community card list drew empty cards). Now Just reports each definition (`JustContext.customElementDefinedHook`):
// the name joins the set, the selector caches are invalidated and the document's elements of that name (shadow trees
// included, define step 18's upgrade candidates) are reported as mutated so they restyle.
//
// Needs Just with `customElementDefinedHook`. `HYDRADOM_JUST_CUSTOM_DEFINED_LEGACY=1` = not installed (old).
// `HYDRADOM_JUST_CUSTOM_DEFINED_DEBUG=1` prints `[JustDefined]`.

import Foundation
import Just

nonisolated extension JustPageHost {
    static let customDefinedLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_CUSTOM_DEFINED_LEGACY"] == "1"
    static let customDefinedDebug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_CUSTOM_DEFINED_DEBUG"] == "1"

    /// Installs the definition hook on the page realm. `mutated` is the host's mutation hook.
    func installCustomElementDefinedHook(_ ctx: JustContext, mutated: @escaping (HNode) -> Void) {
        guard !Self.customDefinedLegacy else { return }
        let document = config.document
        ctx.customElementDefinedHook = { name in
            let tag = name.lowercased()
            var names = HNode.definedCustomElements
            guard names.insert(tag).inserted else { return }
            HNode.definedCustomElements = names
            HNode.bumpSelectorEpoch()
            // The elements of that name, shadow-including (one walk per definition, as on JeffJS pages).
            var found: [HNode] = []
            var stack: [HNode] = [document]
            while let n = stack.popLast() {
                if n.lowercasedTagName == tag { found.append(n) }
                if let root = n.shadowRoot { stack.append(root) }
                stack.append(contentsOf: n.children)
            }
            if Self.customDefinedDebug { print("[JustDefined] <\(tag)> defined: \(found.count) elements restyle") }
            for n in found { mutated(n) }
        }
    }
}
