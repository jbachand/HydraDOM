#if canImport(UIKit) && !os(watchOS)
import Foundation
import UIKit

// MARK: - Navigation decisions for the host app
//
// `HydraStreamBrowser` followed every navigation. An app embedding it (like a WKWebView host with
// `webView(_:decidePolicyFor:decisionHandler:)`) can now decide each one before anything happens: the host's own
// `load`, a tapped link, a page's `location` assign / replace / reload, a form submission. Same-document fragment
// navigations are asked too (WebKit asks for them). Back / forward traversals of the browser's own list are not asked.
//   browser.decidePolicy = { request, decide in
//       decide(request.url.host == "example.com" ? .allow : .openElsewhere)
//   }
// `.allow` continues as before; `.cancel` drops the navigation (the page stays); `.openElsewhere` hands the request
// to `onOpenElsewhere` (default: `UIApplication.shared.open`, e.g. Safari) and the page stays. The decision may come
// later (asynchronously); only the newest pending request is applied, as a newer navigation supersedes an older one.
// No decider = every navigation is allowed (old behaviour). `HYDRADOM_NAV_POLICY_LEGACY=1` ignores the decider.
// `HYDRADOM_URL_DEBUG=1` prints `[HydraStreamURL] policy …` lines.
public enum HydraNavigationPolicy: Sendable {
    case allow
    case cancel
    case openElsewhere
}

extension HydraStreamBrowser {
    nonisolated static let navPolicyLegacy = ProcessInfo.processInfo.environment["HYDRADOM_NAV_POLICY_LEGACY"] == "1"

    /// True when the request went to the host's decider (the navigation continues, or not, from its answer).
    func askPolicy(_ request: HydraNavigationRequest) -> Bool {
        guard !Self.navPolicyLegacy, let decide = decidePolicy else { return false }
        policyGeneration &+= 1
        let gen = policyGeneration
        decide(request) { [weak self] policy in
            Task { @MainActor in self?.applyPolicy(policy, to: request, generation: gen) }
        }
        return true
    }

    private func applyPolicy(_ policy: HydraNavigationPolicy, to request: HydraNavigationRequest, generation gen: Int) {
        guard gen == policyGeneration else {
            if Self.debug { print("[HydraStreamURL] policy for \(request.url.absoluteString) superseded or answered twice") }
            return
        }
        policyGeneration &+= 1   // a second answer to the same request is ignored
        if Self.debug { print("[HydraStreamURL] policy \(policy) for \(request.kind.rawValue) \(request.url.absoluteString)") }
        switch policy {
        case .allow: navigateAllowed(request)
        case .cancel: break
        case .openElsewhere:
            if let open = onOpenElsewhere { open(request) } else { UIApplication.shared.open(request.url) }
        }
    }
}
#endif
