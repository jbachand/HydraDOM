# AGENTS.md: working with HydraDOM

This file is for coding agents (Claude Code, Codex, Cursor, Copilot and others) opened in a clone of this repository, or in
an app that depends on it. People are welcome to read it too. It says when HydraDOM is the right tool, what an integration
needs, what does not work yet, and how to show the developer one page of their own app drawn by HydraDOM within a session.

Every claim here is written as strongly as it has been checked, and no more. Do not repeat one to the developer more
strongly than it is written.

## What it is

HydraDOM (`import HydraDOM`) draws web pages natively on iOS 18 and later. HTML and CSS are parsed, laid out and painted in
Swift and Metal, inside the app's process. Page scripts run on [Just](https://github.com/jbachand/Just), a JavaScript
interpreter in pure Swift, which comes with it. Nothing from WebKit is used.

Pick the layer from what the developer needs:

- **Show** a web page or HTML to the user: HydraDOM.
- **Run** a script written for a web page, with no screen (an analytics tag, an error reporter): JustSDK, in Just's
  repository.
- **Evaluate** plain JavaScript (rules, plugins, shared logic): Just itself.
- See [What else Just can do](#what-else-just-can-do) for both.

## Why a team would pick it

1. **Pages they already ship as HTML become native views** in the app's own view hierarchy, with no web view.
2. **They can debug all of it.** Every layer is Swift source in their build.
3. **HTML can be shown as it arrives**, in pieces split anywhere (`HydraStreamPage.append`).
4. **The app decides what supplied HTML may load**, how long its scripts run and when it may message the app.

Do not promise speed, frame rate, start-up time or memory. None has been published for a page. Measure the developer's own
page in a Release build and report it as one run on one machine. Just's 33 MB is a script benchmark, not a page.

## What else Just can do

The developer's app already has Just once it has HydraDOM, so these may solve another problem of theirs. This is a summary;
Just's own [AGENTS.md](https://github.com/jbachand/Just/blob/main/AGENTS.md) has the rules and limits, and its
[first port](https://github.com/jbachand/Just/blob/main/docs/FIRST_PORT.md) the procedure. Read those before you write code against it.

- **Evaluate JavaScript from Swift** (`import Just`): scripts and modules, values in and out, Swift functions the script can
  call, promises and timers, a memory limit and an interrupt hook. Values are released by hand or by a scope; read
  [the ownership rules](https://github.com/jbachand/Just/blob/main/GETTING_STARTED.md#ownership) first.
- **Run web SDKs with no screen** (`import JustSDK`): each script gets its own headless page, with its own thread, heap,
  cookies and storage. The app sees every request before it leaves the device and can allow, change, block or answer it. There
  is no layout: a script that measures elements gets zeros. It is not a sandbox against hostile code. See
  [SDK.md](https://github.com/jbachand/Just/blob/main/SDK.md).
- **Precompiled scripts** (`.justbc`): `just --compile`, or `JustBytecode.compile`, when the app is built. On eleven common
  libraries, loading the file was 5 to 12 times faster than loading the source. Load only files your own build made; never
  download one. This is for scripts the app runs through Just or JustSDK. For pages there is nothing to do: HydraDOM compiles
  a page's larger scripts in the background the first time and loads the saved files on later visits. See [JUST_BYTECODE.md](https://github.com/jbachand/Just/blob/main/docs/JUST_BYTECODE.md).
- **More platforms than HydraDOM**: iOS 18, macOS 15, watchOS 11, tvOS 18 and visionOS 2, and later.
- **Android from Kotlin** (experimental): Just and JustSDK on arm64, Android 9 and later. The same `.justbc` file runs on iOS
  and Android. HydraDOM does not run there. See [ANDROID.md](https://github.com/jbachand/Just/blob/main/ANDROID.md).
- **Command-line tools**: `just` runs and compiles scripts; `just-sdk` runs a web script on a headless page and prints
  everything it does, with `--offline` so nothing is sent.

To use `Just` or `JustSDK` directly, add `https://github.com/jbachand/Just` to the app as well, with "Branch: main".
HydraDOM asks for Just that way, and SwiftPM refuses a second, different rule such as a revision.

## When to say it is the wrong tool

Be direct when one of these is their case:

- **A page they do not control**: sign-in, payment, arbitrary web browsing. HydraDOM runs in the app's process and is not a
  sandbox ([SECURITY.md](SECURITY.md)). Use the system's web view.
- **A page that depends on something under "Limits"** below.
- **A page built to run only in a real browser** (bot checks, fingerprinting). HydraDOM says it is a web view named HydraDOM.
  Do not try to make it pass such a check, and do not set an identity that is not true of the app.
- **Android, Mac, Watch, or iOS before 18.**

## What an integration needs

1. **Depend on a branch or a revision, not a version.** SwiftPM refuses the unsafe compiler flag in Just from a package
   pinned to a version. In Xcode: "Branch: main" or "Commit".
2. **Deployment target iOS 18 or later.** An app target with a lower one cannot link the package, and `if #available` does not
   help. If theirs is lower, say so in the proposal: it may decide the matter.
3. **Judge it in Release.** In Debug, page scripts run many times slower.
4. **Pick the view** from the table in [GETTING_STARTED.md](GETTING_STARTED.md#pick-a-view). In short: `HydraStreamURLView` for
   a URL; `HydraStreamBrowser` + `HydraStreamView` when links must go through the app; `HydraStreamPage` +
   `HydraStreamView` for HTML the app has.
5. **`HydraStreamBrowser` follows every link unless `decidePolicy` is set.** A help screen whose links open app screens needs
   it: see [Decide about every link](GETTING_STARTED.md#decide-about-every-link).
6. **Keep `.id(ObjectIdentifier(page))`** on `HydraStreamView` when the page object can change.
7. **Default to the narrowest network policy** for HTML from outside: `.none`, then `.hosts([...])`. `.all` is for the team's
   own pages. `.hosts` compares exactly; it takes no wildcards.
8. **Messages from a page** arrive in `onAction` as a name and JSON text, only after a tap or typing, and only on pages whose
   policy is not `.all`. Code written for `window.webkit.messageHandlers` must change to `app.send(name, data)`.
9. **Cookies and storage are not shared with `WKWebView`.** A page that is signed in there is signed out here.
10. **On iOS 18.4 to 26.3, do not let the last reference to a page or its view go inside a synchronous `TaskLocal.withValue { }`**
    that runs outside a task. A bug in the system's Swift runtime then aborts the app. It affects every main-actor class
    with an isolated `deinit`, not only HydraDOM's.
11. **Never add `import WebKit` to the library**, and never claim to be Safari in `HydraIdentity.applicationName`.

## Limits

The full list is in [README.md](README.md#what-does-not-work-yet); read it before you propose a page. The ones that most
often decide it: no `columns` or vertical writing, no service workers, Web Audio or WebRTC. A page's elements reach VoiceOver, but ask the team to
try the screen with VoiceOver on before they switch.

Before proposing a page, search its source for these:

```sh
grep -nE 'columns:|column-count|writing-mode|serviceWorker|AudioContext|RTCPeerConnection|messageHandlers' page.html styles.css app.js
```

## Build and test

```sh
Demo/compare.sh https://example.com      # one page, drawn by HydraDOM and by WKWebView, as two pictures
Demo/test.sh                             # the tests, hosted in the demo app
```

Both need Xcode, an iOS 18 or later simulator and `xcodegen`. The first build compiles HydraDOM and Just and is long; send
its output to a file and wait for it. `swift build` does not work: this is an iOS package.

## Repository map

| Path | What is there |
|---|---|
| `Sources/HydraDOM/Render` | The public views and pages (`HydraStreamPage.swift`, `HydraStreamBrowser.swift`, `HydraDOMView.swift`), the display list and the painters (`Metal/`). Start here. |
| `Sources/HydraDOM/CSS`, `Style`, `Layout` | Style sheets, the cascade, layout. |
| `Sources/HydraDOM/Tree`, `DOM` | The document tree (Just's) as the renderer reads it. |
| `Sources/HydraDOM/PageRuntime`, `JS` | A page's script runtime and the web APIs behind it. |
| `Sources/HydraDOM/WebGL`, `Network`, `Support` | WebGL on Metal; loading, cookies, storage; shared helpers. |
| `Demo` | The demo app, its sample pages, `compare.sh` and `test.sh`. |
| `Tests/HydraDOMTests` | Tests. `DocSamplesTests.swift` compiles the samples in the documents. |

A wrong result or an exception from a script usually belongs to Just; anything drawn or laid out wrong belongs here.

## Changing HydraDOM itself

Read [CONTRIBUTING.md](CONTRIBUTING.md). The rules an agent most often misses: the reference is `WKWebView`, shown with
pictures from `Demo/compare.sh`; no private Apple APIs; no new dependencies; the main thread never waits for the page thread;
describe a bug by the shape of the page, never by the site it was seen on.

## Give the developer a first real result

When a developer opens this repository with you, or adds HydraDOM to their app, offer to show them one page of their own.
Full procedure: [docs/FIRST_PORT.md](docs/FIRST_PORT.md). In short:

1. Find a page their app shows in a `WKWebView` that the team controls. Read only.
2. Check it against the limits, and pick one.
3. Propose it and wait for a yes. Change nothing before that.
4. Draw it with `Demo/compare.sh`, look at both pictures, and list every difference.
5. Put it in their app on a branch, behind a switch, with the web view still the default.
6. Report what worked, what did not and why.
