---
name: hydradom-first-port
description: Show one real page from the developer's own app (a WKWebView screen for a page the team controls, bundled HTML, HTML from their API) drawn by HydraDOM next to WKWebView, then put it in their app behind a switch. Use when a developer is new to HydraDOM, asks how to start, or asks whether HydraDOM fits their app.
---

# First port onto HydraDOM

Follow [docs/FIRST_PORT.md](../../../docs/FIRST_PORT.md) step by step. Read [AGENTS.md](../../../AGENTS.md) first if it is
not already in context: it has the integration rules and the limits.

1. Find the developer's app. In a clone of HydraDOM, ask for its path. Search it for `WKWebView`,
   `SFSafariViewController`, `loadHTMLString`, `NSAttributedString` HTML and bundled `.html` files. Read only.
2. Pick the single best page using the table in docs/FIRST_PORT.md, step 2. Note the "not a first port" cases and why.
3. Write the proposal, then stop and wait for the developer's answer. Change nothing in their app before a yes.
4. Prove it outside their app with `Demo/compare.sh <their page>`: a picture from HydraDOM and one from WKWebView, on the
   same simulator. Look at both and list every difference, and every script error it printed.
5. Integrate it on a new branch in their repository, behind a switch, with the web view still the default.
6. Report the comparison, what worked, what failed and why, and one next step.
