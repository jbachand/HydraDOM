import Foundation

/// This package's version, also the number in the User-Agent (`HydraDOM/0.1.0`).
nonisolated public enum HydraDOMVersion {
    public static let string = "0.1.0"
}

/// Who a page is told it runs in: an app's web view, by the name HydraDOM. The User-Agent is WKWebView's own form,
/// `Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148
/// HydraDOM/0.1.0`, with no `Version/` or `Safari/` token: a page in an app does not claim to be a browser.
nonisolated public enum HydraIdentity {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var name: String?

    /// The end of the User-Agent, like `WKWebViewConfiguration.applicationNameForUserAgent`. Set it once at launch,
    /// before the first page. nil = `Mobile/15E148 HydraDOM/<version>`.
    public static var applicationName: String? {
        get { lock.lock(); defer { lock.unlock() }; return name }
        set { lock.lock(); name = newValue; lock.unlock() }
    }

    static var productName: String { "HydraDOM/\(HydraDOMVersion.string)" }

    static var mobileUserAgent: String {
        webView("iPhone; CPU iPhone OS \(BrowserUserAgent.iPhoneOSToken(ProcessInfo.processInfo.operatingSystemVersion)) like Mac OS X",
                applicationName ?? "Mobile/15E148 \(productName)")
    }

    static var desktopUserAgent: String { webView("Macintosh; Intel Mac OS X 10_15_7", applicationName ?? productName) }

    private static func webView(_ system: String, _ name: String) -> String {
        "Mozilla/5.0 (\(system)) AppleWebKit/605.1.15 (KHTML, like Gecko)" + (name.isEmpty ? "" : " " + name)
    }
}
