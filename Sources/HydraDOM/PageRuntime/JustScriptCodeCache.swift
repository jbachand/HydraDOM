// JustScriptCodeCache.swift — Just's code cache for page scripts. Compiled only with HYDRADOM_ENGINE_JUST.
//
// A classic `<script>` (inline or external) of at least `HYDRADOM_JUST_CODE_CACHE_MIN_BYTES` (2048) runs from source the
// first time; its text is then compiled off the page thread to a `.justbc` file (`JustBytecode.compile`, verified
// against a direct compile) and saved. The next load of a page with the same script text runs that file through
// `eval(bytecode:)` (no parse, no compile; the engine's `JustScriptCodeCache` hook, Just API/ScriptCodeCache.swift).
// Results are the same as from source (docs/JUST_BYTECODE.md in the engine); a file the engine refuses is deleted and
// the script runs from source.
//
// ES modules (`<script type="module">`, static imports, `import()`; a code host ships nothing else) go through the same
// store: the engine asks for the module's file when it would parse it. A module file is `m-<sha>.justbc` (the same text
// compiles differently as a module). `HYDRADOM_JUST_CODE_CACHE_MODULES=0` = modules always compile from source.
//
// Key: SHA-256 of the script text (the filename is passed at load, so the same library on two URLs shares a file).
// Directory: `Caches/JustCodeCache/v1-<engine identity>/<sha>.justbc`: another engine build starts empty and the old
// directories are deleted. `<sha>.unsupported` remembers a script the compiler refused (a syntax error, a
// construct it does not support) so it is not compiled again. LRU by mtime under
// `HYDRADOM_JUST_CODE_CACHE_MB` (200 phone, 24 watch).
//
// Switches: `HYDRADOM_JUST_CODE_CACHE_LEGACY=1` or `HYDRADOM_JUST_CODE_CACHE=0` = off (every script compiles from source, the old
// behaviour); on by default on the phone, off on the watch unless `HYDRADOM_JUST_CODE_CACHE=1` (the compile needs two
// scratch heaps). `HYDRADOM_JUST_CODE_CACHE_DEBUG=1` logs every hit / save. Logs: `[JustCodeCache] …`.
// Cleared by "Clear All Caches" (`clearAll()`).
//
// Threading: the hook runs on the page thread (hash + a memory-mapped read); compiles run one at a time on a
// 64 MB-stack worker thread (the parser recurses with the source's nesting).

import CryptoKit
import Foundation
import Just

nonisolated final class JustScriptCodeCacheStore: JustScriptCodeCache, @unchecked Sendable {
    /// nil when off.
    static let shared: JustScriptCodeCacheStore? = enabled ? JustScriptCodeCacheStore() : nil

    private static let env = ProcessInfo.processInfo.environment

    static var enabled: Bool {
        if env["HYDRADOM_JUST_CODE_CACHE_LEGACY"] == "1" { return false }
        if let v = env["HYDRADOM_JUST_CODE_CACHE"] { return v == "1" }
        #if os(watchOS)
        return false
        #else
        return true
        #endif
    }

    static let minBytes = env["HYDRADOM_JUST_CODE_CACHE_MIN_BYTES"].flatMap(Int.init) ?? 2048
    static let budgetBytes = DiskCacheBudget.bytes(env: "HYDRADOM_JUST_CODE_CACHE_MB", iOS: 200, watch: 24)
    static let modulesEnabled = env["HYDRADOM_JUST_CODE_CACHE_MODULES"] != "0"
    static let debug = env["HYDRADOM_JUST_CODE_CACHE_DEBUG"] == "1"
    static let rootName = "JustCodeCache"

    static var root: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(rootName, isDirectory: true)
    }

    let directory: URL?
    private let lock = NSLock()
    private var pending: Set<String> = []
    private var jobs: [(key: String, source: String, filename: String, passes: JustPassSwitches, module: Bool)] = []
    private let wake = DispatchSemaphore(value: 0)
    private var worker: Thread?

    // Counters for the summary line (`summary`).
    private var hits = 0, saved = 0, refused = 0, unsupported = 0, loadMs = 0.0

    private init() {
        let dirName = "v2-" + JustVersion.string + "-" + JustBytecode.isa
        directory = Self.root?.appendingPathComponent(dirName, isDirectory: true)
        if let root = Self.root, let dir = directory {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // Files from other engine builds can never load here.
            for old in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            where old.lastPathComponent != dirName {
                try? FileManager.default.removeItem(at: old)
                print("[JustCodeCache] removed \(old.lastPathComponent) (another engine build)")
            }
        }
    }

    static func key(_ source: String) -> String {
        var s = source
        let digest = s.withUTF8 { SHA256.hash(data: UnsafeRawBufferPointer($0)) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func file(_ key: String, _ ext: String) -> URL? {
        directory?.appendingPathComponent(key + "." + ext)
    }

    // MARK: JustScriptCodeCache (page thread)

    func bytecode(forScript source: String, filename: String) -> Data? { read(source, filename, module: false) }
    func scriptRanFromSource(_ source: String, filename: String, passes: JustPassSwitches) {
        enqueue(source, filename, passes, module: false)
    }
    func bytecodeRefused(_ error: JustBytecodeError, forScript source: String, filename: String) {
        refuse(error, source, filename, module: false)
    }
    func bytecode(forModule source: String, url: String) -> Data? { read(source, url, module: true) }
    func moduleCompiledFromSource(_ source: String, url: String, passes: JustPassSwitches) {
        enqueue(source, url, passes, module: true)
    }
    func bytecodeRefused(_ error: JustBytecodeError, forModule source: String, url: String) {
        refuse(error, source, url, module: true)
    }

    private static func key(_ source: String, module: Bool) -> String { (module ? "m-" : "") + key(source) }

    private func read(_ source: String, _ filename: String, module: Bool) -> Data? {
        guard source.utf8.count >= Self.minBytes, !module || Self.modulesEnabled else { return nil }
        let t = CFAbsoluteTimeGetCurrent()
        let key = Self.key(source, module: module)
        guard let url = file(key, JustBytecode.fileExtension),
              let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        DiskCacheBudget.touch(url)
        let ms = (CFAbsoluteTimeGetCurrent() - t) * 1000
        lock.lock(); hits += 1; loadMs += ms; lock.unlock()
        if Self.debug { print("[JustCodeCache] hit \(module ? "module " : "")\(filename) \(source.utf8.count / 1024) KB source, \(data.count / 1024) KB file (\(String(format: "%.1f", ms)) ms hash+map)") }
        return data
    }

    private func enqueue(_ source: String, _ filename: String, _ passes: JustPassSwitches, module: Bool) {
        guard source.utf8.count >= Self.minBytes, !module || Self.modulesEnabled, let dir = directory else { return }
        let key = Self.key(source, module: module)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent(key + "." + JustBytecode.fileExtension).path)
            || fm.fileExists(atPath: dir.appendingPathComponent(key + ".unsupported").path) { return }
        lock.lock()
        guard pending.insert(key).inserted else { lock.unlock(); return }
        jobs.append((key, source, filename, passes, module))
        if worker == nil {
            let thread = Thread { [weak self] in self?.runWorker() }
            thread.name = "hydradom.just-code-cache"
            thread.stackSize = 64 << 20
            thread.qualityOfService = .utility
            worker = thread
            thread.start()
        }
        lock.unlock()
        wake.signal()
    }

    private func refuse(_ error: JustBytecodeError, _ source: String, _ filename: String, module: Bool) {
        let key = Self.key(source, module: module)
        if let url = file(key, JustBytecode.fileExtension) { try? FileManager.default.removeItem(at: url) }
        lock.lock(); refused += 1; lock.unlock()
        print("[JustCodeCache] refused \(filename): \(error) (deleted; ran from source)")
    }

    // MARK: Compile worker

    private func runWorker() {
        while true {
            wake.wait()
            lock.lock()
            guard !jobs.isEmpty else { lock.unlock(); continue }
            let job = jobs.removeFirst()
            lock.unlock()
            compile(job.key, job.source, job.filename, job.passes, module: job.module)
            lock.lock(); pending.remove(job.key); lock.unlock()
        }
    }

    private func compile(_ key: String, _ source: String, _ filename: String, _ passes: JustPassSwitches, module: Bool) {
        guard let dir = directory else { return }
        let t = CFAbsoluteTimeGetCurrent()
        var options = JustBytecode.CompileOptions(filename: filename)
        options.passes = passes
        options.module = module
        do {
            let data = try JustBytecode.compile(source: source, options: options)
            try data.write(to: dir.appendingPathComponent(key + "." + JustBytecode.fileExtension), options: .atomic)
            lock.lock(); saved += 1; lock.unlock()
            if Self.debug {
                print("[JustCodeCache] saved \(module ? "module " : "")\(filename) \(source.utf8.count / 1024) KB → \(data.count / 1024) KB in \(Int((CFAbsoluteTimeGetCurrent() - t) * 1000)) ms")
            }
            DiskCacheBudget.enforceSoon(dir, budgetBytes: Self.budgetBytes)
        } catch let error as JustBytecodeError {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(key + ".unsupported").path, contents: Data())
            lock.lock(); unsupported += 1; lock.unlock()
            print("[JustCodeCache] not cached \(filename): \(error)")
        } catch {
            print("[JustCodeCache] save failed \(filename): \(error.localizedDescription)")
        }
    }

    /// One line for the page report / console: what this process got from the cache.
    var summary: String {
        lock.lock(); defer { lock.unlock() }
        return "hits=\(hits) (hash+map \(String(format: "%.1f", loadMs)) ms) saved=\(saved) refused=\(refused) unsupported=\(unsupported) pending=\(pending.count)"
    }

    /// "Clear All Caches".
    static func clearAll() {
        guard let root else { return }
        try? FileManager.default.removeItem(at: root)
        if let dir = shared?.directory { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    }
}
