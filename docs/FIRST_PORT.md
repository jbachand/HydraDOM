# First port: one page of the developer's own app

This is the procedure a coding agent follows to show a developer HydraDOM working on something they ship, in one session.
[AGENTS.md](../AGENTS.md) says when HydraDOM fits and what an integration needs; read it first.

The point is a real page and an honest comparison: their page, drawn by HydraDOM and by `WKWebView`, with every difference
named. A page that turns out not to fit, with a clear reason, is a useful result too.

## Ground rules

- **Ask before touching their code.** Steps 1 to 3 only read.
- **No surprises on their servers.** Opening a page loads it for real, analytics included. Say so in the proposal, and use a
  staging address or a local copy when they have one. Do not submit forms.
- **Work on a branch, behind a switch.** The web view stays the default until they decide otherwise.
- **Look at the pictures.** Do not say that a page matches because it built and loaded.

## 1. Find their pages

If you were opened in a clone of HydraDOM, ask for the path to their app. Then search it, without changing anything:

```sh
grep -rnE 'WKWebView|SFSafariViewController|loadHTMLString|loadFileURL|messageHandlers|WKUserScript|\.html"' --include='*.swift' --include='*.m' .
find . -name '*.html' -not -path '*/node_modules/*' -not -path '*/Pods/*' -not -path '*/.build/*'
```

For each web view, note which page it shows, who controls the page, whether the user must be signed in, whether the app and
the page exchange messages, and the app's deployment target (HydraDOM needs iOS 26.2).

## 2. Pick one page

| Candidate, best first | Why it is a good first port | What the developer sees |
|---|---|---|
| A bundled HTML file (terms, licences, help, onboarding) | No network, no sign-in, the same input every time | The two pictures, and the screen without a web view |
| A public page on the team's own site (help, an article, a promotion) | One line of code to show; easy to compare | The two pictures, with every difference listed |
| HTML from the team's API (a message, a receipt, a product description) | The app already has the string; a network policy covers what it loads | The same HTML in both, and what it tried to load |
| HTML that arrives in pieces | `append` shows it as it comes | The page growing, without a reload for every piece |

Not a first port. Say why if it is the only thing you found:

- A page the team does not control, a sign-in page or a payment page. Keep it in the system's web view.
- A page that needs something in the [list of what does not work yet](../README.md#what-does-not-work-yet). Read the page's
  source for it now, with the search in [AGENTS.md](../AGENTS.md#limits).
- A page behind a sign-in done in `WKWebView`: cookies are not shared, so it would show signed out.

## 3. Propose it and wait

One short message, then stop until the developer answers:

- **What**: the screen and the page, in their words.
- **Why it fits**, from the table, about their code.
- **What they will see**: two pictures of the page and a list of differences.
- **What could stop it**: the limits that are close, and the deployment target if it is below 26.2.
- **What happens on their side**: which address will be loaded and how often, and that their code stays as it is until they
  say yes.

## 4. Prove it outside their app

In a clone of HydraDOM:

```sh
Demo/compare.sh https://www.example.com/help
```

It builds the demo app, opens the page with each engine on the same simulator, and saves `compare/hydradom.png` and
`compare/webview.png`, with the page's script errors and its `load` time printed. The first build is long.

- A bundled page: serve its folder (`python3 -m http.server 8080 --directory path/to/html`) and compare
  `http://localhost:8080/help.html`.
- HTML from an API: save it to a file and do the same.
- A page that keeps drawing after its load event: `WAIT=25 Demo/compare.sh ...`.
- If it ends with a "no load event" message, do not use the pictures. Look at `compare/hydradom.log` first.

Open both pictures and go through them from top to bottom: missing content first, then fonts, spacing, colours, images. Then
open the demo by hand (run `xcodegen` in `Demo/`, open the project, choose "Compare with WKWebView"), scroll, and tap the
page's controls. For each difference, look for it in the list of what does not work yet. For one that is not there, cut the
page down until the smallest version still shows it.

Show the developer both pictures and the list before you go on.

## 5. Put it in their app

On a new branch, add HydraDOM by branch or revision, and put it behind a switch. For a page whose links go through the app,
use `HelpPage` from [Getting started](../GETTING_STARTED.md#decide-about-every-link):

```swift
struct HelpScreen: View {
    let url: URL
    @AppStorage("useHydraDOM") private var useHydraDOM = false     // the web view stays the default

    var body: some View {
        if useHydraDOM {
            HelpPage(url: url)
        } else {
            Text("the existing web view")
        }
    }
}
```

For HTML the app has, make a `HydraStreamPage` with the narrowest network policy that shows it, `append` the string and call
`finish()`. If the page used `messageHandlers`, map each message to `app.send(name, data)` and `onAction`.

Build in Release, and run the screen both ways.

## 6. Compare and report

In plain words:

- Whether it worked, on which page, simulator or phone, and in which build.
- The two pictures and every difference, each marked as a listed limit, a new bug, or something their page can avoid.
- What the switch would remove if they kept it, and what it would add: the package, and an app about 29 MB larger before
  compression, going by the demo app. Measure theirs.
- Anything you measured, as one run on one machine.
- What you would do next, as one suggestion.

For a new bug, offer to open an issue in HydraDOM's repository (or Just's, for a script error) with the smallest page that
shows it. Describe it by the shape of the page, not by the developer's product or site.
