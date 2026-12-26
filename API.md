# API reference

What an app uses. The module has more `public` types than this (style, layout and network types that are public for
reasons inside the package). They are not documented and can change or disappear; do not build on them.

Everything here lives on the main actor unless it says otherwise. A page's scripts, style and layout run on a thread of
their own, one for all pages of the app.

## Views

### `HydraStreamURLView`

`init(url: URL, dark: Bool? = nil, showsTestState: Bool = false)`

A page at a URL that follows its own links and forms. `dark: nil` follows the system. A new `url` loads the new page.
`showsTestState` adds a line of text under the page for UI tests.

### `HydraStreamView`

`init(page: HydraStreamPage, scrolls: Bool = true)`

Shows a `HydraStreamPage`. With `scrolls: false` it is as tall as the page and does not scroll. A page lays out once it is
in a view, because that is where its width comes from.

### `HydraDOMView`

`init(html: String, baseURL: URL, dark: Bool = false)`

A document with no scripts. Links do nothing. Images load from any host.

### `HydraDOMURLView`

`init(url: URL, dark: Bool = false, showsTestState: Bool = false, onNavigate: @escaping (URL) -> Void = { _ in })`

An older view for a page at a URL. It restyles the whole page after every change, so it is slower than `HydraStreamURLView`.
Prefer the others.

## `HydraStreamBrowser`

An `ObservableObject` that loads URLs, one page at a time, with a back and forward list.

| Member | |
|---|---|
| `init(dark: Bool = false)` | |
| `load(_ url: URL)` | Opens a URL as a new entry. |
| `reload()`, `goBack()`, `goForward()` | Going back or forward loads the page again and restores its scroll position. |
| `navigate(_ request: HydraNavigationRequest)` | A navigation with a kind and, for a form, a body. |
| `page: HydraStreamPage?` | The page to show. A new object for every document. |
| `url`, `isLoading`, `canGoBack`, `canGoForward` | |
| `failure: String?` | Why there is no page. Not set for an HTTP error status that came with a page. |
| `decidePolicy: ((HydraNavigationRequest, @escaping @Sendable (HydraNavigationPolicy) -> Void) -> Void)?` | Asked before every navigation except back and forward. Answer once: `.allow`, `.cancel` or `.openElsewhere`. |
| `onOpenElsewhere: ((HydraNavigationRequest) -> Void)?` | Where `.openElsewhere` goes. Not set: the system opens it. |
| `openWindow: ((_ url: URL, _ opener: URL?) -> Void)?` | A frame opened a window after a tap. Not set: this page goes there. |
| `dark: Bool` | Restyles the current page when changed. |
| `edgeSwipe` | Put `HydraEdgeSwipeHost(controller: browser.edgeSwipe)` behind the page for back and forward swipes. |

`mailto:` and `tel:` links go to the system. For the navigation hooks see
[Decide about every link](GETTING_STARTED.md#decide-about-every-link).

## `HydraStreamPage`

One document. An `ObservableObject`.

`init(baseURL: URL, dark: Bool = false, network: HydraNetworkPolicy = .none, scripts: Bool = true, limits: HydraScriptLimits = .none)`

`baseURL` has a placeholder default; pass one when the HTML has relative links or uses cookies or storage.

| Member | |
|---|---|
| `append(_ chunk: String)` | The next piece of the document. |
| `finish()` | The end of the document. Deferred scripts and the `load` event follow. |
| `close()` | Stops the page's scripts and frees them. |
| `evaluate(_ source: String, echo: Bool = true, completion: ((String) -> Void)?)` | Runs JavaScript in the page. The completion gets the result as text, or `Error: …`. |
| `ownsScroll: Bool` | Set to `true` before the first render when the page fills the screen. |
| `onPullToRefresh` | Pull to refresh, when set. |
| `onNavigate: ((URL) -> Void)?` | The user tapped a link. |
| `onNavigationRequest: ((HydraNavigationRequest) -> Void)?` | The page asked to go somewhere: `location`, a form. Only with `network: .all`. |
| `onLoaded: (() -> Void)?`, `loaded` | The `load` event ran. |
| `onAlert: ((String) -> Void)?` | `alert()` text. The script does not wait. |
| `onAction: ((_ name: String, _ json: String) -> Void)?` | `app.send(name, data)` from the page. |
| `onPaint` | A frame reached the screen. |
| `console`, `scriptErrors` | Lines so far. |
| `stats: HydraStreamStats` | Counts and timings, for debugging. |
| `text(ofElementID:)`, `controlValue(ofElementID:)`, `simulateUserEdit(elementID:value:)`, `simulateTap(buttonText:)` | For tests. |

## `HydraNetworkPolicy`

What a page may load. It covers script requests, style sheets, images, fonts, video and audio.

- `.none`: nothing. The default.
- `.hosts(["images.example.com"])`: these hosts, compared exactly in lower case.
- `init(allows: (URL) -> Bool)`: your own rule. It is called from other threads.
- `.all`: an ordinary web page. Only this one has WebSocket, workers and navigation requests, and it has no
  `app.send`.

## `HydraScriptLimits`

`init(taskSeconds: Double = 0, memoryBytes: Int = 0)`; 0 is no limit. `taskSeconds` is processor time for one script, event or
timer. `.none` is the default, and `.answer` is 2 seconds and 128 MB.

## `HydraNavigationRequest`

`url`, `kind` (`.link`, `.assign`, `.replace`, `.reload`, `.form`, `.traverse`, `.popup`) and `post`, a form's body.

## `HydraIdentity`, `HydraDOMVersion`

`HydraIdentity.applicationName: String?` is the end of the User-Agent, like `applicationNameForUserAgent` in WebKit. Set it
before the first page. `HydraDOMVersion.string` is this package's version.

## Environment variables

`HYDRADOM_*` variables turn single behaviours off or print what they do. They are for work on HydraDOM itself, are read
once at launch, and are not part of the API.
