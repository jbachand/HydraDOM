// JustPageScriptLoader.swift — a Just page's script and module fetcher (`ctx.scriptLoader`, `installModuleLoader`).
// Moved out of ScriptEngine.swift on 2026-12-22 so the HydraDOM package's page loader (HydraPage) shares it with the
// browser. Compiled only with HYDRADOM_ENGINE_JUST.

import Foundation
import Just

/// Requests originate on the page thread. The engine's completions post their results back to it.
nonisolated final class JustPageScriptLoader: JustModuleFetchHost, @unchecked Sendable {
    private weak var page: JustPageHost?
    private let fetcher: HTMLFetcher
    private let userAgent: String
    private let documentURL: URL

    init(page: JustPageHost, fetcher: HTMLFetcher, userAgent: String, documentURL: URL? = nil) {
        self.page = page
        self.fetcher = fetcher
        self.userAgent = userAgent
        self.documentURL = documentURL ?? page.config.url
    }

    private struct Completion<Value>: @unchecked Sendable {
        let call: (Value) -> Void
    }

    func fetchClassic(_ request: JustScriptFetchRequest, completion: @escaping (JustScriptFetchResult) -> Void) {
        guard let url = URL(string: request.url), allowsScriptURL(url) else { completion(.failure); return }
        let reply = Completion(call: completion)
        Task {
            do {
                if url.scheme == "http" || url.scheme == "https" {
                    let response = try await fetcher.fetchScriptResponse(url: url, userAgent: userAgent)
                    reply.call(.success(source: response.text, mutedErrors: !response.hasSameOrigin(as: documentURL)))
                } else {
                    let source = try await Self.scriptSource(url: url, fetcher: fetcher, userAgent: userAgent)
                    reply.call(.success(source: source, mutedErrors: page?.blobURLs.resolve(url) == nil))
                }
            } catch {
                reply.call(.failure)
            }
            page?.wakeSoon()
        }
    }

    func fetchModule(_ request: JustModuleFetchRequest, completion: @escaping (JustModuleFetchResult) -> Void) {
        guard let url = URL(string: request.url), allowsScriptURL(url) else {
            completion(.failure(message: "Invalid module URL"))
            return
        }
        let reply = Completion(call: completion)
        let json = request.moduleType == "json"
        let credentials = request.credentials
        let integrity = request.integrity
        Task {
            do {
                if url.isFileURL {
                    let data = try Data(contentsOf: URL(fileURLWithPath: url.path).standardizedFileURL)
                    guard HTMLFetcher.matchesScriptIntegrity(data, integrity) else { throw URLError(.cannotDecodeContentData) }
                    reply.call(.success(source: String(decoding: data, as: UTF8.self), url: url.absoluteString, mimeType: nil))
                } else if url.scheme == "blob" {
                    guard let entry = BlobURLStore.resolve(url) else { throw URLError(.fileDoesNotExist) }
                    let data = Data(entry.bytes)
                    guard HTMLFetcher.matchesScriptIntegrity(data, integrity) else { throw URLError(.cannotDecodeContentData) }
                    reply.call(.success(source: String(decoding: data, as: UTF8.self), url: url.absoluteString, mimeType: entry.type))
                } else {
                    let (source, finalURL, mimeType) = try await fetcher.fetchJustModule(
                        url: url, documentURL: documentURL, userAgent: userAgent, json: json, credentials: credentials,
                        integrity: integrity
                    )
                    reply.call(.success(source: source, url: finalURL.absoluteString, mimeType: mimeType))
                }
            } catch {
                reply.call(.failure(message: error.localizedDescription))
            }
            page?.wakeSoon()
        }
    }

    private func allowsScriptURL(_ url: URL) -> Bool {
        if let policy = page?.config.effectiveNetworkPolicy, url.scheme == "https" || url.scheme == "http", !policy(url) {
            if JustPageHost.networkDebug { print("[JustNet] blocked script \(url.absoluteString)") }
            return false
        }
        if url.isFileURL { return documentURL.isFileURL }
        if url.scheme == "blob" { return page?.blobURLs.resolve(url) != nil }
        return url.scheme == "https" || url.scheme == "http" || url.scheme == "data"
    }

    /// A classic script that is not http(s): a `blob:` URL from the blob URL store, or a `file:` URL (same rules as
    /// `ScriptEngine.fetchScriptSource`).
    static func scriptSource(url: URL, fetcher: HTMLFetcher, userAgent: String) async throws -> String {
        if url.scheme?.lowercased() == "blob" {
            guard let entry = BlobURLStore.resolve(url) else { throw URLError(.fileDoesNotExist) }
            return String(data: entry.bytes, encoding: .utf8) ?? String(decoding: entry.bytes, as: UTF8.self)
        }
        guard url.isFileURL else { return try await fetcher.fetchScript(url: url, userAgent: userAgent) }
        let data = try Data(contentsOf: URL(fileURLWithPath: url.path).standardizedFileURL)
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }
}
