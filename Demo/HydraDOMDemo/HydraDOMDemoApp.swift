import HydraDOM
import SwiftUI

/// Launch arguments, so a script can open one page and take a picture of it (see ../compare.sh):
///   -url <address>     open this page instead of the list; `sample:<name>` is a file in Samples/
///   -engine webview    draw it with WKWebView, the reference, instead of HydraDOM
@main
struct HydraDOMDemoApp: App {
    static let arguments = UserDefaults.standard

    var body: some Scene {
        WindowGroup {
            if let url = Self.arguments.string(forKey: "url").flatMap(PageAddress.url) {
                if Self.arguments.string(forKey: "engine") == "webview" {
                    ReferenceWebView(url: url).ignoresSafeArea(edges: .bottom)
                } else {
                    BrowserPage(url: url, reportsToConsole: true)
                }
            } else {
                DemoList()
            }
        }
    }
}

enum PageAddress {
    static func url(_ text: String) -> URL? {
        if text.hasPrefix("sample:") {
            return Bundle.main.url(forResource: String(text.dropFirst(7)), withExtension: "html", subdirectory: "Samples")
        }
        return URL(string: text.contains("://") ? text : "https://" + text)
    }
}

struct DemoList: View {
    @State private var address = "https://example.com"
    @State private var opened: Opened?

    struct Opened: Hashable { let url: URL; let sideBySide: Bool }

    private let samples = [("article", "An article"), ("form", "A form with a script"), ("drawing", "Canvas and SVG")]

    var body: some View {
        NavigationStack {
            List {
                Section("Your page") {
                    TextField("Address", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Open in HydraDOM") { open(address, sideBySide: false) }
                    Button("Compare with WKWebView") { open(address, sideBySide: true) }
                }
                Section("Samples") {
                    ForEach(samples, id: \.0) { name, title in
                        Button(title) { open("sample:" + name, sideBySide: false) }
                    }
                }
                Section("HTML in a string") {
                    NavigationLink("HydraDOMView") { InlineHTML() }
                }
            }
            .navigationTitle("HydraDOM")
            .navigationDestination(item: $opened) { page in
                Group {
                    if page.sideBySide { SideBySide(url: page.url) } else { BrowserPage(url: page.url) }
                }
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    private func open(_ text: String, sideBySide: Bool) {
        opened = PageAddress.url(text).map { Opened(url: $0, sideBySide: sideBySide) }
    }
}

/// HTML the app already has. No scripts run and nothing is fetched.
struct InlineHTML: View {
    var body: some View {
        HydraDOMView(html: """
            <style>
              body { margin: 20px; font: 17px/1.5 -apple-system }
              .note { border-left: 4px solid #3367d6; padding: 8px 14px; background: #eef3fe; border-radius: 6px }
            </style>
            <h2>Order confirmed</h2>
            <p class="note">Drawn by <b>HydraDOM</b> from a string, with no web view.</p>
            """, baseURL: URL(string: "https://example.com/")!)
    }
}
