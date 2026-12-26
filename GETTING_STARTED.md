# Getting started with HydraDOM

Every sample here is in `Tests/HydraDOMTests/DocSamplesTests.swift`, compiled the way an app would write it.
[Install instructions](README.md#install) are in the README, and the full list of calls in the [API reference](API.md).

## Pick a view

| You have | Use | Scripts | Network |
|---|---|---|---|
| A URL | `HydraStreamURLView` | yes | yes |
| A URL, and your own toolbar or link handling | `HydraStreamBrowser` + `HydraStreamView` | yes | yes |
| HTML in the app, whole or arriving in pieces | `HydraStreamPage` + `HydraStreamView` | yes, or off | none, some hosts, or all |
| A short, fixed piece of HTML | `HydraDOMView` | no | see below |

## A page at a URL

```swift
struct ArticleScreen: View {
    var body: some View {
        HydraStreamURLView(url: URL(string: "https://example.com/")!)
    }
}
```

It loads the document, follows links and forms in place, scrolls, and follows the system's light or dark appearance.

## A page with your own controls

```swift
struct BrowserScreen: View {
    @StateObject private var browser = HydraStreamBrowser()

    var body: some View {
        Group {
            if let page = browser.page {
                HydraStreamView(page: page).id(ObjectIdentifier(page))
            } else if let failure = browser.failure {
                Text(failure)
            } else {
                ProgressView()
            }
        }
        .onAppear { browser.load(URL(string: "https://example.com/")!) }
        .toolbar {
            Button("Back", systemImage: "chevron.left") { browser.goBack() }.disabled(!browser.canGoBack)
            Button("Reload", systemImage: "arrow.clockwise") { browser.reload() }
        }
    }
}
```

Keep the `.id(...)`: every navigation makes a new page, and the view must be new with it. An HTTP error such as 404 shows
the page the server sent, as Safari does; `failure` is set when there was no answer at all.

## Decide about every link

`HydraStreamBrowser` asks `decidePolicy` before every navigation: your own `load`, a tapped link, a script setting
`location`, a form. Here the page's own host stays in the page and everything else goes to the app:

```swift
struct HelpPage: View {
    let url: URL
    @StateObject private var browser = HydraStreamBrowser()
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if let page = browser.page {
                HydraStreamView(page: page).id(ObjectIdentifier(page))
            } else if let failure = browser.failure {
                Text(failure)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            guard browser.url == nil else { return }
            browser.decidePolicy = { [host = url.host()] request, decide in
                decide(request.url.host() == host ? .allow : .openElsewhere)      // or .cancel
            }
            browser.onOpenElsewhere = { openURL($0.url) }
            browser.load(url)
        }
    }
}
```

Without `decidePolicy` every navigation is followed. The answer may come later, from any thread; a newer navigation replaces
one that is waiting. Going back and forward is not asked. `decidePolicy` is about documents; it does not stop a page's
images or requests, which is what a [network policy](#html-with-scripts-and-a-message-back-to-the-app) is for.

## HTML with scripts, and a message back to the app

```swift
@MainActor
func makePollPage(vote: @escaping (String) -> Void) -> HydraStreamPage {
    let page = HydraStreamPage(network: .hosts(["images.example.com"]),
                               limits: HydraScriptLimits(taskSeconds: 2, memoryBytes: 64 << 20))
    page.onAction = { name, json in
        if name == "vote" { vote(json) }        // json is what the page sent: check it like any outside input
    }
    page.append("""
        <h2>Lunch?</h2>
        <button onclick="app.send('vote', { choice: 'soup' })">Soup</button>
        <button onclick="app.send('vote', { choice: 'salad' })">Salad</button>
        """)
    page.finish()
    return page
}
```

- Show it with `HydraStreamView(page: page)`. In a list or a chat, `HydraStreamView(page: page, scrolls: false)` is as tall as
  its content.
- Call `append` as often as you like, with the text split anywhere, then `finish()` once.
- `app.send(name, data)` exists on pages whose network is not `.all`. It returns `false` and does nothing unless the user
  tapped or typed in the page in the last 5 seconds.
- The default network policy is `.none`. `.hosts([...])` matches host names exactly.
- A script over `taskSeconds` is stopped; the page's other scripts still run. After three, the page's scripts are turned off.
- `page.evaluate("document.title") { print($0) }` runs JavaScript in the page and gives you the result as text.
- Call `close()` when you are done with a page you keep a reference to.

## A short, fixed piece of HTML

```swift
struct ReceiptView: View {
    let html: String
    var body: some View {
        HydraDOMView(html: html, baseURL: URL(string: "https://example.com/")!)
    }
}
```

It runs no scripts, loads no `<link>` style sheets, and its links do nothing. **It does load the
images the HTML names, from any host**, so use `HydraStreamPage` with a network policy for HTML you did not write. It lays the document out on
the main thread each time the view's body runs, so keep it to short documents.

## Your app's name

```swift
HydraIdentity.applicationName = "MyApp/3.1"     // once, at launch, before the first page
```

The User-Agent then ends in `MyApp/3.1` instead of `Mobile/15E148 HydraDOM/0.1.0`. Use something true of your app.

## When a page looks wrong

1. Run a **Release** build. In Debug, scripts are slow enough that a page can look broken while it is still starting.
2. Read `page.scriptErrors` and `page.console`.
3. Draw it next to the web view: `Demo/compare.sh <address>`.
4. Check the [list of what does not work yet](README.md#what-does-not-work-yet).
5. Cut the page down to the smallest one that shows it, and open an issue with that.
