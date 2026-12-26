import HydraDOM
import SwiftUI
import WebKit   // the reference only: an app that ships HydraDOM does not need it

/// A page with its scripts, links and forms: `HydraStreamBrowser` loads it, `HydraStreamView` shows it.
struct BrowserPage: View {
    let url: URL
    var reportsToConsole = false
    @StateObject private var browser = HydraStreamBrowser()

    var body: some View {
        Group {
            if let page = browser.page {
                HydraStreamView(page: page).id(ObjectIdentifier(page))
            } else if let failure = browser.failure {
                ContentUnavailableView("Could not load the page", systemImage: "wifi.slash", description: Text(failure))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { if browser.url == nil { browser.load(url) } }
        .task { if reportsToConsole { await report() } }
    }

    /// Lines compare.sh reads: when the load event ran, and every script error.
    private func report() async {
        let start = ContinuousClock.now
        var shown = 0, loaded = false
        while !Task.isCancelled {
            if let page = browser.page {
                for error in page.scriptErrors.dropFirst(shown) { print("[demo] script error: \(error)") }
                shown = page.scriptErrors.count
                if page.loaded, !loaded {
                    loaded = true
                    print("[demo] loaded \(browser.url?.absoluteString ?? "") in \((ContinuousClock.now - start).formatted(.units(allowed: [.milliseconds])))")
                }
            }
            if let failure = browser.failure, !loaded { loaded = true; print("[demo] failed: \(failure)") }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

struct SideBySide: View {
    let url: URL
    var body: some View {
        HStack(spacing: 1) {
            column("HydraDOM") { BrowserPage(url: url) }
            column("WKWebView") { ReferenceWebView(url: url) }
        }
        .background(Color(.separator))
    }

    private func column(_ title: String, @ViewBuilder _ page: () -> some View) -> some View {
        VStack(spacing: 0) {
            Text(title).font(.caption).padding(4).frame(maxWidth: .infinity).background(.bar)
            page().background(Color(.systemBackground))
        }
    }
}

struct ReferenceWebView: UIViewRepresentable {
    let url: URL
    /// Prints the line compare.sh waits for.
    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { print("[demo] loaded \(view.url?.absoluteString ?? "")") }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            print("[demo] failed: \(error.localizedDescription)")
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.navigationDelegate = context.coordinator
        if url.isFileURL { view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent()) } else { view.load(URLRequest(url: url)) }
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
