# Contributing to HydraDOM

Thank you for looking at HydraDOM. This page says what a change needs before it can be merged.

## Ground rules

- **The reference is Mobile Safari.** For anything a page can see or a user can notice (layout, painting, events, script
  results), the right answer is what `WKWebView` does on the same iOS version. A rendering change comes with a page that
  shows it and pictures from both: `Demo/compare.sh` makes them.
- **No WebKit in the library.** `import WebKit` belongs in the demo app and in tests, never under `Sources/`.
- **No private Apple APIs.** No selectors by name, no runtime symbol lookup, no swizzling. Apps that ship HydraDOM go through App Review.
- **One dependency.** HydraDOM depends on [Just](https://github.com/jbachand/Just), its JavaScript engine, and on system
  frameworks. Do not add another package.
- **An honest identity.** A page is told it runs in an app's web view named HydraDOM. Changes that make it claim to be
  Safari or Chrome, or that treat one site or one bot check specially, are declined.
- **Every behaviour change comes with a test** where a test can show it.
- **One concern per pull request.** A fix and a refactor are two pull requests.
- **Performance claims come with numbers**: the page, the device or simulator, the build, before and after.
- **Describe a bug by the shape of the page**, not by the site it was seen on: "an absolutely positioned child of an
  inline box in a flex item", with a small page that shows it. Tests, comments and commit messages follow the same rule.
- **Match the file you are editing** in naming, layout and comment style. Comment why, not what.

## Build and test

You need Xcode 26.2 or later (development uses Xcode 27.1 with Swift 6.4), an iOS simulator, and
[xcodegen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
Demo/test.sh                             # builds the demo app and runs the tests in it
Demo/compare.sh sample:article           # one page, drawn by HydraDOM and by WKWebView
```

- The tests run hosted in the demo app, because HydraDOM draws into a window and a bare `xctest` process has none.
- Tests that open and close pages skip below iOS 26.4: the older concurrency runtime aborts under XCTest when it frees
  main-actor objects. Use a newer simulator, and say in the pull request what was skipped.
- To build against your own checkout of Just, set `HYDRADOM_JUST_PATH` to its path before resolving packages.

## Rules for particular areas

- **Threads.** The page's tree, scripts, style and layout belong to the page thread; views belong to the main thread. The
  main thread never waits for the page thread.
- **Deep pages.** A walk over the document must not need stack in proportion to its depth on the main thread, which has
  1 MB on a phone. Use an explicit stack.
- **Isolation.** The package's default isolation is the main actor. Top-level declarations used off it are `nonisolated`.
- **Public API.** Update `API.md`, and the sample in both the document and `Tests/HydraDOMTests/DocSamplesTests.swift`.
- **Switches.** Many behaviours have a `HYDRADOM_<NAME>_LEGACY=1` environment variable that brings back what the code did
  before, and a `..._DEBUG=1` one that prints what it does. They are for finding which change moved a page, and are not API.

## What needs an issue first

- New public API, or changes to existing public API.
- A new subsystem, or support for a new platform.
- Changes to the threading model or to the display list format.

## Pull requests

1. Branch from `main`.
2. Make the change and add tests. Run `Demo/test.sh`.
3. Write a commit message that says what changed and why, in plain words.
4. Open the pull request. Describe how you tested it and list anything that was skipped.

A bug in how a script runs (a wrong result, an exception that Safari does not throw) usually belongs in
[Just](https://github.com/jbachand/Just).

## Security problems

Do not open a public issue for a security problem. Follow [SECURITY.md](SECURITY.md).

## Licence

By contributing you agree that your contribution is licensed under the terms in `LICENSE`.
