# HydraDOM

HydraDOM draws web pages natively on iOS. It parses HTML and CSS, lays the page out, runs its scripts and paints it with
Metal, all inside your app: no `WKWebView`, no WebKit, no separate web process.

```swift
import HydraDOM

struct ArticleScreen: View {
    var body: some View {
        HydraStreamURLView(url: URL(string: "https://example.com/")!)
    }
}
```

- Library product: `HydraDOM` (`import HydraDOM`). Page scripts run on [Just](https://github.com/jbachand/Just), a
  JavaScript interpreter in pure Swift.
- Guides: [Getting started](GETTING_STARTED.md), [API reference](API.md)
- For coding agents: [AGENTS.md](AGENTS.md), [first port](docs/FIRST_PORT.md)
- [Contributing](CONTRIBUTING.md), [Security](SECURITY.md), [Changelog](CHANGELOG.md), [Notices](NOTICE.md)

## Why HydraDOM

- **Your web pages as native views.** A help page, an article, a receipt or an onboarding flow you already ship as HTML
  becomes a SwiftUI view in your app's own view hierarchy, with its own style sheets and scripts.
- **You can see and step through all of it.** Parser, cascade, layout, painter and script engine are Swift source in your
  build. A page that draws wrong is something you can debug, not a process you can only talk to through messages.
- **HTML as it arrives.** `HydraStreamPage` takes a document in pieces, split anywhere, and draws what it has so far.
- **The app decides what a page may reach.** For HTML you supply, a network policy covers its requests, style sheets, images, fonts, video and
  audio, and limits cap a script's time and memory. A page can message the app only after the user taps or types in it.
- **Standard HTML, CSS and JavaScript, with no C++ and no bridge to write.** The page is an ordinary web page. The same
  file still works in a browser.

Using a coding agent? [AGENTS.md](AGENTS.md) tells it how to integrate HydraDOM, what does not work yet, and how to show
you one of your own app's pages in HydraDOM next to `WKWebView` as a first test ([docs/FIRST_PORT.md](docs/FIRST_PORT.md)).

## How Just, JustSDK and HydraDOM fit together

Just is the engine. JustSDK and HydraDOM are both built on it, and each layer can be used without the others above it.

| You want to | Use | It runs on |
|---|---|---|
| **Show** a web page or HTML to the user | HydraDOM, this repository | iOS 18 and later |
| **Run** a script written for a web page, with nothing on screen (an analytics tag, an error reporter, your site's own logic) | [JustSDK](https://github.com/jbachand/Just/blob/main/SDK.md), in Just's repository | iOS 18, macOS 15, watchOS 11, tvOS 18, visionOS 2 and later; Android from Kotlin (experimental) |
| **Evaluate** plain JavaScript under your app's control (rules, plugins, shared logic) | [Just](https://github.com/jbachand/Just) | The same as JustSDK |

HydraDOM brings Just with it. An app that also uses `Just` or `JustSDK` directly adds Just's package too, with
"Branch: main". HydraDOM asks for Just that way, and SwiftPM refuses a second, different rule such as a revision. What else Just does, in short:
[AGENTS.md](AGENTS.md#what-else-just-can-do).

## Status

Version 0.1.0, not tagged yet. **This is an early release.** The API can change between commits, pages will draw
differently from Safari in places, and it has not had an independent security review.

- iOS 18 and later, iPhone. The package builds for iPad, but iPad has not been a target.
- Not on Android, macOS, watchOS, tvOS or visionOS. (Just runs on more platforms; HydraDOM does not.)
- Developed with Xcode 27.1 (Swift 6.4). It also builds and passes its tests with Xcode 26.6.

### What works

The package's tests and the demo's sample pages pass on an iOS 18.0 simulator too. The list below was checked on iOS 26.2 and
27.1 simulators, in the demo app against `WKWebView` on the same page or by the package's tests:

- Block, inline, flex, grid, table and positioned layout, floats, sticky and fixed boxes, custom properties, media and
  container queries, nesting and `:has()`, transforms (3D too), filters, gradients, transitions, `@keyframes` and `element.animate()`,
  web fonts, right-to-left text.
- Scripts and modules, the DOM, custom elements and shadow DOM, `fetch` and `XMLHttpRequest`, WebSocket, workers,
  WebAssembly, cookies, `localStorage`, IndexedDB, and the intersection, resize and mutation observers.
- Canvas 2D, WebGL 1 and 2, inline SVG, `<video>`, and `iframe`s, with their scripts.
- Links, forms (GET and POST), the system's look for ranges, colors, files and dates, history, text fields and the keyboard,
  dark mode, EventSource.

### What does not work yet

Layout and painting:

- Multi-column layout (`columns`) and vertical text (`writing-mode`) are laid out as ordinary horizontal blocks.

Scripts:

- `confirm()` and `prompt()` answer as if dismissed, and `alert()` is not shown unless you handle it.
- Missing: service workers and the Cache API, Web Audio, WebRTC, WebGPU, media source streaming, passkeys,
  Apple Pay, view transitions and Temporal. A page that needs one of these will not work.
- There is no JIT, as in any engine an app can ship. Script-heavy pages start more slowly than in `WKWebView`.

Embedding:

- Going back loads the page again; there is no back and forward cache.
- `HydraDOMView` has no network policy: it loads images from any host.
- No custom request headers, no user scripts and no content rules.
- Selecting text with a long press is new and has not been tested much.
- VoiceOver gets a page's headings, links, buttons, images with their `alt` text, fields and text. That is checked by a test of
  the elements, not yet by people who use VoiceOver every day. Try your own page with it before you switch.
- A page that runs only in a real browser (bot checks, some sign-in and payment pages) may refuse to run. HydraDOM says it
  is a web view named HydraDOM and does not work around such checks. Keep those pages in the system's own web view.

### Not measured

No figures for frame rate, start-up time or memory on a device are published, because they have not been measured in a way
that would hold up. In particular, Just's published 33 MB is the peak of its script benchmarks, not of a page. HydraDOM
draws the page inside your app, so the page's memory counts against your app; a large page uses far more than a small one.
Measure your own page, in a Release build, on a phone.

The demo app is 29 MB (Release, arm64 simulator, not compressed), nearly all of it HydraDOM and Just.

## Install

Swift Package Manager. In Xcode, add `https://github.com/jbachand/HydraDOM` and choose "Branch: main" or "Commit". In a
manifest:

```swift
dependencies: [
    .package(url: "https://github.com/jbachand/HydraDOM", branch: "main"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "HydraDOM", package: "HydraDOM")]),
]
```

Depend on a branch or a revision, not a version: Just is built with an unsafe compiler flag in release, and SwiftPM
refuses that from a package pinned to a version.

**Run your app in Release when you judge speed.** In Debug, page scripts run many times slower.

## Try it on your own page

You need Xcode with an iOS 18 or later simulator, and [xcodegen](https://github.com/yonaskolb/XcodeGen).

```sh
git clone https://github.com/jbachand/HydraDOM && cd HydraDOM
Demo/compare.sh https://example.com
```

That builds the demo app and saves two pictures of the page, one drawn by HydraDOM and one by `WKWebView`. Any address your
Mac can reach works, including a local server. To browse by hand, run `xcodegen` in `Demo/` and open the project.

## Identity

A page is told the truth about where it runs. The User-Agent is `WKWebView`'s own form, ending in `HydraDOM/0.1.0`, with no
`Safari/` or `Version/` token. Set `HydraIdentity.applicationName` to use your app's name instead.

## Licence

MIT; see `LICENSE`. Text measuring follows [Pretext](https://github.com/chenglou/pretext), and default styles follow WebKit's
values; see [NOTICE.md](NOTICE.md).
