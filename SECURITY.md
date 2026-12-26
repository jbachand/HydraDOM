# Security policy

## Reporting a vulnerability

Report security problems privately. Do not open a public issue, pull request or discussion for them.

Use GitHub's private vulnerability reporting on this repository, <https://github.com/jbachand/HydraDOM>: open the
**Security** tab and choose **Report a vulnerability**. The report is visible only to you and the maintainer. There is no
e-mail address for reports.

Please include the commit you tested, the iOS version, a page that reproduces the problem (as small as you can make it),
what happens and what you expected, and whether the problem is already public anywhere. Please allow time for a fix to be
released before you publish details. Reporters are credited in the changelog unless they ask not to be.

A problem in the JavaScript engine itself can be reported to [Just](https://github.com/jbachand/Just) the same way. If you
are not sure which one it is, report it here.

## Supported versions

HydraDOM has no tagged release yet. Fixes are made on the `main` branch only.

## Read this before you show pages you do not control

**HydraDOM is not a sandbox.** `WKWebView` runs a page in a separate process with fewer rights than the app. HydraDOM runs
the page inside your app's own process: its HTML parser, its image decoding and its scripts all have the app's memory
around them. A memory-safety bug that a page can reach is a bug in your app's process. HydraDOM and Just have not had an
independent security review.

So:

- Use it for pages you control, or content you have reason to trust. Keep sign-in pages, payment pages and arbitrary web
  browsing in the system's own web view.
- For HTML that came from someone else, keep the default `HydraNetworkPolicy.none` or list the hosts it needs with
  `.hosts`, and set `HydraScriptLimits`. `HydraDOMView` has no policy: it loads images from any host. Pass `scripts: false` when it needs no scripts.
- Treat what arrives in `onAction` and `onAlert` as input from outside: check the name and the data.
- Cookies and storage are kept in the app's container, shared by every HydraDOM page in the app and separated by origin.
- `HydraStreamBrowser`, `HydraStreamURLView` and `HydraDOMURLView` load any URL they are given or follow.

## What counts as a vulnerability

When the contents of a page can cause it:

- memory corruption, or reading memory that does not belong to the page;
- a page reading another origin's cookies, storage or documents, or a cross-origin response the server did not share;
- a request that gets past the page's `HydraNetworkPolicy`, other than the media sources named above;
- `app.send` reaching the app without a tap or typing in the page before it;
- a script that keeps running past `HydraScriptLimits`.

## What does not

- A page that makes itself slow or uses a lot of memory when no limits are set.
- Problems that need the app to load a page it was told not to trust with `network: .all`.
- A page that looks different from Safari. That is a bug; open an issue.
