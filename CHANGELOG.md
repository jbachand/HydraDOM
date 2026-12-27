# Changelog

Notable changes to HydraDOM. Versions will follow semantic versioning once the first one is tagged.

## Unreleased

- An `iframe` on a streamed page is drawn. It came up empty before.
- Taps, typing and links work in a frame that has no scripts of its own, and a frame's scripts read what is typed.
- Style sheets, their imports and web fonts of a streamed page follow `<base href>`.
- The minimum is iOS 18.0 instead of 26.2.
- Builds with Xcode 26.6 as well as Xcode 27.1.
- The README shows how Just, JustSDK and HydraDOM fit together, and AGENTS.md sums up what else Just can do.

## 0.1.0

The first public version. No tag yet; the API can still change.

- Web pages drawn natively on iOS 26.2 and later, with no `WKWebView`: `HydraStreamURLView` and `HydraStreamBrowser` load
  a URL with its style sheets, images, fonts and scripts, follow links and forms, and keep a back and forward list.
- `HydraStreamPage` and `HydraStreamView` show HTML the app has, whole or as it arrives, with scripts, a network policy,
  script limits and a way for the page to send messages to the app.
- `HydraDOMView` shows an HTML string with no scripts.
- Page scripts run on Just, off the main thread, together with style and layout. Painting is on the GPU with Metal.
- Pages are told they run in a web view named HydraDOM; `HydraIdentity.applicationName` sets another name.
