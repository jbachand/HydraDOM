import Foundation

// MARK: - Document base URL (HTML §2.4.1 / §4.2.3)
//
// Every URL-valued attribute that the document fetches or follows — `<script
// src>`, `<link href>`, `<img src>`/`srcset`, `<a href>`, media, `@import` in a
// `<style>`, `url()` in a `<style>`/`style` attribute — is parsed relative to the
// **document base URL**, not the document's own URL:
//
//   * the document base URL is the *frozen base URL* of the first `base`
//     element that has an `href` attribute in the document, **in tree order**
//     (not only in `<head>`), else the document's fallback base URL (its URL;
//     about:blank / about:srcdoc inherit from their creator — the caller's
//     `fallback`);
//   * the frozen base URL is that `href` parsed relative to the fallback base
//     URL (never relative to another base), and the fallback when it does not
//     parse. WebKit (`Document::processBaseElement`) also refuses `data:` and
//     `javascript:` base URLs.
//
// Template contents are not in the document tree, so a `<base>` inside a
// `<template>` does not count. The walk stops at the first match; a document
// with no `<base>` costs one pre-order walk, so callers compute it once per
// batch (a script batch, a stylesheet pass, a renderer rebuild), not per URL.
//
// The document URL itself (`location`, cookies, Referer, the page cache key)
// stays the document's URL: only resource *resolution* goes through here.
nonisolated enum DocumentBaseURL {
    /// The document base URL of the tree containing `node` (any node of it).
    static func of(_ node: HNode, fallback: URL) -> URL {
        var root = node
        while let parent = root.parent { root = parent }
        guard let href = firstBaseHref(in: root) else { return fallback }
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty href parses to the fallback base URL itself.
        guard !trimmed.isEmpty else { return fallback }
        guard let url = URL(string: trimmed, relativeTo: fallback)?.absoluteURL,
              let scheme = url.scheme?.lowercased() else { return fallback }
        if scheme == "data" || scheme == "javascript" { return fallback }
        return url
    }

    /// `href` of the first `base` element with an `href` attribute, in tree order.
    private static func firstBaseHref(in root: HNode) -> String? {
        var stack: [HNode] = [root]
        while let node = stack.popLast() {
            if node.nodeType == .element, let tag = node.tagName {
                if tag == "base", isHTML(node), let href = node.attributes["href"] { return href }
                // Template contents are a separate DocumentFragment.
                if tag == "template" { continue }
            }
            let children = node.children
            var i = children.count
            while i > 0 { i -= 1; stack.append(children[i]) }
        }
        return nil
    }

    private static func isHTML(_ node: HNode) -> Bool {
        guard let ns = node.namespaceURI else { return true }
        return ns == HNode.htmlNamespace
    }
}
