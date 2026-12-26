// MediaElementView.swift
//
// <video> / <audio> (HTML §4.8.9-4.8.12, rendering §15.4.2).
//
//   MediaElementCenter      one per process: HNode -> controller registry, the media
//                           "task queue" that hands events to the page's JS engine, the
//                           load-event delay, a small LRU of live AVPlayers, visibility /
//                           background suspension and the audio session.
//   MediaElementController  one per media element: the HTML state machine (networkState,
//                           readyState, paused, seeking, the load / resource-selection /
//                           resource-fetch algorithms, play / pause / seek) on top of
//                           AVURLAsset (metadata) and AVPlayer (data + playback).
//   MediaElementView        what a rendered <video> (or <audio controls>) paints into: an
//                           AVPlayerLayer placed by `object-fit` / `object-position`, the
//                           poster, and an optional minimal controls bar.
//
// The JS side (`ScriptEngine.mediaElementPolyfill`) is only the IDL surface: every member of a media element calls
// `__rnMedia(el, op, arg)` (both engines), and events come back through `window.__rnMediaDispatch(el, type)`, which
// dispatches a trusted, non-bubbling Event through `__nativeEventBridge` and settles pending play() promises.
//
// Timing model: WebKit on iOS (measured against the WKWebView reference with Safari's
// media policy): `preload` never loads past metadata without autoplay / play() / a seek;
// muted media may start without a user gesture, audible media may not; metadata fires
// durationchange, resize, loadedmetadata; for autoplay the order is loadeddata, canplay,
// canplaythrough, play, playing.

#if canImport(UIKit)
import UIKit
import AVFoundation
import Combine

// MARK: - Center

@MainActor
final class MediaElementCenter {

    static let shared = MediaElementCenter()

    /// `HYDRADOM_MEDIA_DEBUG=1` (`SIMCTL_CHILD_RN_MEDIA_DEBUG=1` for a scripted run) prints
    /// every queued media event and player lifecycle step as `[Media] …`.
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_MEDIA_DEBUG"] == "1"

    static func label(_ node: HNode?) -> String {
        guard let node else { return "<gone>" }
        return (node.tagName ?? "?") + (node.attributes["id"].map { "#" + $0 } ?? "")
    }

    /// Live AVPlayers (an AVPlayerItem each) kept at once. a product site stacks a dozen muted looping hero videos;
    /// only the few on screen need a decoder. Players that are not on screen playing go first; past
    /// `hardLivePlayerLimit` even visible ones do.
    static let maxLivePlayers = 4
    static let hardLivePlayerLimit = 6

    /// Page base URL for `src` resolution (set by the JS engine and the renderer).
    var baseURL: URL?
    /// For `<source media>` (set by the renderer).
    var viewport: CSSViewport?
    /// Relayout request after an intrinsic size was stamped (the renderer's image hook).
    var relayout: ((HNode) -> Void)?

    private(set) var appActive = true
    private(set) var scriptsReady = false

    @HWeakRef private var documentRoot: HNode?
    private var controllers: [UUID: MediaElementController] = [:]
    private(set) weak var playbackTransport: (any MediaPlaybackTransport)?
    private var live: [UUID] = []

    private enum QueueItem { case event(HNode, String), action(() -> Void) }
    private var queue: [QueueItem] = []
    private var flushScheduled = false
    private var eventSink: ((HNode, String) -> Void)?
    private var sinkOwner: ObjectIdentifier?

    private var loadWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextWaiter = 0
    private var tickTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var audioSessionMode = 0   // 0 untouched, 1 ambient (muted), 2 playback (audible)

    private init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setAppActive(false) }
        })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setAppActive(true) }
        })
    }

    // MARK: Registry

    /// The controller for `node`, created on first use. A node of a different document
    /// than the current one tears the old document's media down first (navigation).
    func controller(for node: HNode) -> MediaElementController {
        if !pages.isEmpty || !closedPages.isEmpty, let page = registeredPage(containing: node) {
            return prepareController(for: node, transport: pages[page]?.transport, document: page)
        }
        adoptDocumentIfNeeded(of: node)
        return prepareController(for: node, transport: playbackTransport)
    }

    /// `controller(for:)` when the caller knows the document the node is painted in (HydraDOM's video overlays): no
    /// parent walk, so no tree read on main (Just's tree: each read waits for the page thread's hold of the lock; on a
    /// product site a scroll frame waited 122 ms here). `HYDRADOM_MEDIA_MAIN_TREE_READS_LEGACY=1`: the walk (old).
    func controller(for node: HNode, document: HNode?) -> MediaElementController {
        guard !Self.mainTreeReadsLegacy, let document else { return controller(for: node) }
        if pages[document.id] != nil || closedPages.contains(document.id) {
            return prepareController(for: node, transport: pages[document.id]?.transport, document: document.id)
        }
        if document != _documentRoot.unverifiedNode { adoptDocument(document) }
        return prepareController(for: node, transport: playbackTransport)
    }

    func controller(for node: HNode, transport: any MediaPlaybackTransport) -> MediaElementController? {
        if let (id, _) = pages.first(where: { $0.value.transport === transport }) {
            return prepareController(for: node, transport: transport, document: id)
        }
        guard playbackTransport === transport else { return nil }
        return prepareController(for: node, transport: transport)
    }

    /// `document`: the registered stream page the element is in (nil = the current document, the browser's).
    private func prepareController(for node: HNode, transport: (any MediaPlaybackTransport)?,
                                   document: UUID? = nil) -> MediaElementController {
        if let existing = controllers[node.id] { return existing }
        let created = MediaElementController(node: node, center: self)
        created.documentID = document ?? _documentRoot.unverifiedNode?.id
        created.playbackTransport = transport
        controllers[node.id] = created
        ensureTimer()
        return created
    }

    func existingController(for node: HNode) -> MediaElementController? {
        controllers[node.id]
    }

    private func adoptDocumentIfNeeded(of node: HNode) {
        var top = node
        var hops = 0
        while let parent = top.parent, hops < 4096 { top = parent; hops += 1 }
        guard top.nodeType == .document, top != documentRoot else { return }
        adoptDocument(top)
    }

    /// The page's JS engine starts on `root`: a different document than the current
    /// one releases the previous page's media.
    func beginDocument(_ root: HNode) {
        if pages[root.id] != nil || closedPages.contains(root.id) { return }
        if root != documentRoot { adoptDocument(root) }
    }

    /// A new document: every player of the previous one is paused and released (registered stream pages keep theirs).
    func adoptDocument(_ root: HNode) {
        if pages.isEmpty { releaseAll() } else {
            let registered = Set(pages.keys)
            release { c in c.documentID.map { !registered.contains($0) } ?? true }
        }
        documentRoot = root
        scriptsReady = false
        playbackTransport = nil
    }

    // MARK: Network policy per document (2026-12-26)

    /// A HydraDOM page's `HydraNetworkPolicy` (`HydraStreamPage(network:)` other than `.all`), by its document: the
    /// controller's own fetch and the poster obey it, as images and links do (HydraPageImages.refusedByPolicy). Without
    /// the Just transport (`.none` / `.hosts` pages) the controller picks and loads the source itself, so the policy
    /// has to reach it here. Keyed by the element's document (the center is shared; a page never gets another page's
    /// policy). A refused source takes the failed-load path (`error`, MEDIA_ERR_SRC_NOT_SUPPORTED, NETWORK_NO_SOURCE);
    /// a refused poster does not show. data: / blob: / file: are not network. No policy registered (the browser, `.all`,
    /// the UIKit renderer) = unchanged.
    /// `HYDRADOM_MEDIA_ELEMENT_POLICY_LEGACY=1`: media elements ignore the page's policy (old).
    /// `HYDRADOM_MEDIA_ELEMENT_POLICY_DEBUG=1`: a `[MediaPolicy]` line per refusal.
    static let elementPolicyLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_MEDIA_ELEMENT_POLICY_LEGACY"] == "1"
        if on { print("[MediaPolicy] media elements ignore the page's network policy (HYDRADOM_MEDIA_ELEMENT_POLICY_LEGACY=1)") }
        return on
    }()
    static let elementPolicyDebug = ProcessInfo.processInfo.environment["HYDRADOM_MEDIA_ELEMENT_POLICY_DEBUG"] == "1"
    private var networkPolicies: [UUID: @Sendable (URL) -> Bool] = [:]

    func setNetworkPolicy(_ allows: (@Sendable (URL) -> Bool)?, document: HNode) {
        guard !Self.elementPolicyLegacy else { return }
        networkPolicies[document.id] = allows
    }

    /// True when the page of `document` may not request `url` (`what`: for the debug line). An element whose document
    /// is not known (nil: no controller yet) is refused while any page has a policy (several pages at once,
    /// `HYDRADOM_PER_PAGE_STORES_LEGACY=1`: allowed, old).
    func refusesNetwork(_ url: URL, document: UUID?, what: String) -> Bool {
        guard !Self.elementPolicyLegacy, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard let document else {
            guard !networkPolicies.isEmpty, !Self.perPageLegacy else { return false }
            if Self.elementPolicyDebug || Self.perPageDebug { print("[MediaPolicy] refused \(what) \(url.host ?? "?") (document unknown)") }
            return true
        }
        if closedPages.contains(document) {
            if Self.elementPolicyDebug || Self.perPageDebug { print("[MediaPolicy] refused \(what) \(url.host ?? "?") (its page closed)") }
            return true
        }
        guard let allows = networkPolicies[document], !allows(url) else { return false }
        if Self.elementPolicyDebug { print("[MediaPolicy] refused \(what) \(url.host ?? "?")") }
        return true
    }

    // MARK: Several stream pages at once (2026-12-26)
    //
    // The center followed one document: a controller for an element of another document adopted it (every player of the
    // old one released, its transport dropped), so with two HydraDOM stream pages open each page's overlay pass took
    // the media away from the other, and a script-added `<video autoplay>` on the `.all` page never fetched. A stream
    // page registers its document (`registerPage`): its controllers keep its transport, base URL and scripts-ready
    // flag, and no other document adopts them; `unregisterPage` (the page's `close`) releases only its own. The
    // browser's document (the browser app, HydraPage) is the current one as before.
    // `HYDRADOM_PER_PAGE_STORES_LEGACY=1`: no registration (one document at a time, old).

    /// The same switches as `NestedBrowsingContextStore.perPageLegacy` / `perPageDebug` (read here too: this file builds
    /// without the frame store in some targets).
    static let perPageLegacy = ProcessInfo.processInfo.environment["HYDRADOM_PER_PAGE_STORES_LEGACY"] == "1"
    static let perPageDebug = ProcessInfo.processInfo.environment["HYDRADOM_PER_PAGE_STORES_DEBUG"] == "1"

    final class PageEntry {
        @HWeakRef var document: HNode?
        var unverifiedDocument: HNode? { _document.unverifiedNode }
        weak var transport: (any MediaPlaybackTransport)?
        var baseURL: URL?
        var scriptsReady = false
        init(document: HNode, baseURL: URL) {
            self.document = document
            self.baseURL = baseURL
        }
    }
    private var pages: [UUID: PageEntry] = [:]
    /// Documents of stream pages that closed: never adopted, and their elements request nothing.
    private var closedPages: Set<UUID> = []

    func registerPage(_ document: HNode, baseURL: URL) {
        guard !Self.perPageLegacy else { return }
        pages[document.id] = PageEntry(document: document, baseURL: baseURL)
        if Self.perPageDebug { print("[PerPageStores] media: page \(document.id.uuidString.prefix(6)) registered, \(pages.count) page(s)") }
    }

    /// The page closed: its players are released, other pages' keep playing.
    func unregisterPage(_ document: HNode) {
        guard pages.removeValue(forKey: document.id) != nil else { return }
        let id = document.id
        closedPages.insert(id)
        let before = controllers.count
        release { $0.documentID == id }
        if Self.perPageDebug { print("[PerPageStores] media: page \(id.uuidString.prefix(6)) closed, \(before - controllers.count) controller(s) released, \(pages.count) page(s) left") }
    }

    /// The registered page whose document holds `node` (a parent walk), if any.
    private func registeredPage(containing node: HNode) -> UUID? {
        var top = node
        var hops = 0
        while let parent = top.parent, hops < 4096 { top = parent; hops += 1 }
        return pages[top.id] != nil || closedPages.contains(top.id) ? top.id : nil
    }

    func isScriptsReady(_ document: UUID?) -> Bool {
        if let document, let page = pages[document] { return page.scriptsReady }
        return scriptsReady
    }

    /// `isConnected` against the element's own page when it is a registered stream page.
    func isConnected(_ node: HNode, document: UUID?) -> Bool {
        guard let document, let page = pages[document] else { return isConnected(node) }
        guard let root = page.document else { return false }
        var cursor: HNode? = node
        var hops = 0
        while let c = cursor, hops < 4096 {
            if c == root { return true }
            cursor = c.parent
            hops += 1
        }
        return false
    }

    /// Releases the controllers `matching` (one page's, or the browser's beside the registered pages).
    private func release(_ matching: (MediaElementController) -> Bool) {
        let gone = controllers.filter { matching($0.value) }
        guard !gone.isEmpty else { return }
        for (id, c) in gone { c.shutdown(); controllers.removeValue(forKey: id); live.removeAll { $0 == id } }
        queue.removeAll { item in
            if case .event(let node, _) = item { return gone[node.id] != nil }
            return false
        }
        loadEventDelayMayHaveCleared()
    }

    func installPlaybackTransport(_ transport: any MediaPlaybackTransport, document: HNode, baseURL: URL) {
        if let page = pages[document.id] {
            page.transport = transport
            page.baseURL = baseURL
            for controller in controllers.values where controller.documentID == document.id { controller.playbackTransport = transport }
            if Self.perPageDebug { print("[PerPageStores] media: transport for page \(document.id.uuidString.prefix(6))") }
            return
        }
        beginDocument(document)
        self.baseURL = baseURL
        eventSink = nil
        sinkOwner = nil
        playbackTransport = transport
        for controller in controllers.values { controller.playbackTransport = transport }
    }

    func removePlaybackTransport(_ transport: any MediaPlaybackTransport) {
        if let (id, page) = pages.first(where: { $0.value.transport === transport }) {
            page.transport = nil
            page.scriptsReady = false
            release { $0.documentID == id }
            return
        }
        guard playbackTransport === transport else { return }
        playbackTransport = nil
        scriptsReady = false
        releaseAll()
    }

    /// Back/forward cache (BackForwardCache.swift): where a frozen page's media elements were, so a
    /// restore can put them back (WebKit keeps a cached page's media state; ours is rebuilt).
    struct PlaybackState {
        let node: HNode
        let time: Double, playing: Bool, muted: Bool, volume: Double, rate: Double
    }
    func exportPlaybackState() -> [PlaybackState] {
        controllers.values.compactMap { c in
            guard let node = c.node, c.readyState >= MediaElementController.haveMetadata || !c.paused else { return nil }
            return PlaybackState(node: node, time: c.currentTime, playing: !c.paused && !c.ended, muted: c.muted,
                                 volume: c.volume, rate: c.playbackRate)
        }
    }
    /// After the restored document's resource selection restarted (`documentScriptsDidRun`).
    func restorePlaybackState(_ states: [PlaybackState]) {
        for s in states where isConnected(s.node) {
            let c = controller(for: s.node)
            c.setMuted(s.muted)
            c.setVolume(s.volume)
            c.setPlaybackRate(s.rate)
            if s.time > 0 { c.setCurrentTime(s.time) }
            if s.playing { _ = c.play(gesture: true) }   // it was playing: the policy already allowed it
            if Self.debug { print("[Media] restored \(Self.label(s.node)) t=\(s.time) playing=\(s.playing)") }
        }
    }

    func releaseAll() {
        for c in controllers.values { c.shutdown() }
        controllers.removeAll()
        live.removeAll()
        queue.removeAll()
        resumeAllLoadWaiters()
        tickTimer?.invalidate()
        tickTimer = nil
    }

    func isConnected(_ node: HNode) -> Bool {
        guard let root = documentRoot else { return false }
        var cursor: HNode? = node
        var hops = 0
        while let c = cursor, hops < 4096 {
            if c == root { return true }
            cursor = c.parent
            hops += 1
        }
        return false
    }

    /// Parser-inserted classic scripts have run (their listeners exist): every media
    /// element in the document starts its resource selection now, in document order.
    func documentScriptsDidRun(root: HNode) {
        if let page = pages[root.id] { page.scriptsReady = true } else {
            if root != documentRoot { adoptDocument(root) }
            scriptsReady = true
        }
        var stack: [HNode] = [root]
        var visited = 0
        while let n = stack.popLast(), visited < 200_000 {
            visited += 1
            if n.nodeType == .element, let tag = n.tagName, tag == "video" || tag == "audio" {
                controller(for: n).noteConnected()
            }
            let kids = n.flatTreeChildren
            for i in stride(from: kids.count - 1, through: 0, by: -1) { stack.append(kids[i]) }
        }
    }

    /// `documentScriptsDidRun(root:)` when the caller listed the media elements (HydraStreamMedia: on the page thread).
    func documentScriptsDidRun(root: HNode, media: [HNode]) {
        if let page = pages[root.id] { page.scriptsReady = true } else {
            if root != documentRoot { adoptDocument(root) }
            scriptsReady = true
        }
        for n in media { controller(for: n, document: root).noteConnected() }
    }

    // MARK: Event sink (the page's JS engine)

    func installEventSink(owner: AnyObject, _ sink: @escaping (HNode, String) -> Void) {
        eventSink = sink
        sinkOwner = ObjectIdentifier(owner)
    }

    func removeEventSink(owner: AnyObject) {
        guard sinkOwner == ObjectIdentifier(owner) else { return }
        eventSink = nil
        sinkOwner = nil
        releaseAll()
    }

    // MARK: Media element task queue

    /// "Queue a media element task … fire an event named `type`": always asynchronous,
    /// in order, one JS dispatch (and microtask checkpoint) per event.
    func enqueue(_ type: String, at node: HNode) {
        if Self.debug, type != "timeupdate" { print("[Media] event \(Self.label(node)) \(type)") }
        queue.append(.event(node, type))
        scheduleFlush()
    }

    func enqueueAction(_ action: @escaping () -> Void) {
        queue.append(.action(action))
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    private func flush() {
        flushScheduled = false
        let batch = queue
        queue.removeAll()
        for entry in batch {
            switch entry {
            case .event(let node, let type):
                eventSink?(node, type)
            case .action(let action):
                action()
            }
        }
    }

    // MARK: Load event delay (HTML "delaying-the-load-event flag")

    private var anyDelaying: Bool { controllers.values.contains { $0.delayingLoadEvent } }

    /// Waits (bounded) until no media element delays the window `load` event.
    func waitForLoadEventDelay(timeout: TimeInterval) async {
        guard anyDelaying else { return }
        let id = nextWaiter
        nextWaiter += 1
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            loadWaiters[id] = cont
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                MainActor.assumeIsolated { self?.loadWaiters.removeValue(forKey: id)?.resume() }
            }
        }
    }

    func loadEventDelayMayHaveCleared() {
        guard !anyDelaying else { return }
        resumeAllLoadWaiters()
    }

    private func resumeAllLoadWaiters() {
        let waiters = loadWaiters
        loadWaiters.removeAll()
        for (_, cont) in waiters { cont.resume() }
    }

    // MARK: Live players (LRU) and periodic checks

    func noteLive(_ c: MediaElementController) {
        live.removeAll { $0 == c.nodeID }
        live.append(c.nodeID)
        enforceLivePlayerLimit()
        ensureTimer()
    }

    /// Evicts least-recently-active players over the cap. Only players that have
    /// delivered their readiness (so the element's events are not lost) and are not
    /// on screen playing are evicted; a burst of loads may overshoot until the next
    /// check.
    func enforceLivePlayerLimit() {
        while live.count > Self.maxLivePlayers {
            let hard = live.count > Self.hardLivePlayerLimit
            guard let index = live.firstIndex(where: { id in
                guard let c = controllers[id] else { return true }
                return c.isEvictable && (hard || !c.isActivelyPresenting)
            }) else { return }
            let victim = live.remove(at: index)
            controllers[victim]?.releasePlayer()
        }
    }

    /// Room for one more player without evicting a visible one (periodic restarts only).
    var hasRoomForPlayer: Bool { live.count < Self.hardLivePlayerLimit }

    func noteActive(_ c: MediaElementController) {
        guard let i = live.firstIndex(of: c.nodeID), i != live.count - 1 else { return }
        live.remove(at: i)
        live.append(c.nodeID)
    }

    func noteReleased(_ c: MediaElementController) {
        live.removeAll { $0 == c.nodeID }
    }

    private func ensureTimer() {
        guard tickTimer == nil else { return }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        if controllers.isEmpty {
            tickTimer?.invalidate()
            tickTimer = nil
            return
        }
        if offMainTreeReads {
            tickOffMain()
            return
        }
        for c in Array(controllers.values) { c.periodicCheck() }
        enforceLivePlayerLimit()
        if Self.debug { debugTicks += 1; if debugTicks % 10 == 0 { logFootprint() } }
    }

    private var debugTicks = 0

    /// `HYDRADOM_MEDIA_MAIN_TREE_READS_LEGACY=1`: the periodic check, overlay placement and time updates read the element's
    /// liveness and connection on main (old). On Just's tree (HydraDOM package) each read waited for the page thread's
    /// hold of the tree's lock (a product site, scrolling while its videos played: 26-122 ms main stalls with ~1 ms of
    /// main CPU). New: the page thread reads them for every controller and main applies the answers.
    static let mainTreeReadsLegacy: Bool = {
        let on = ProcessInfo.processInfo.environment["HYDRADOM_MEDIA_MAIN_TREE_READS_LEGACY"] == "1"
        if on { print("[Media] media elements read the tree on main (HYDRADOM_MEDIA_MAIN_TREE_READS_LEGACY=1)") }
        return on
    }()
    /// Only on Just's tree with page JS on the page thread (the browser's DOMNode tree is unchanged).
    private var offMainTreeReads: Bool {
        return !Self.mainTreeReadsLegacy && HostHop.threaded
    }
    private var tickReadsInFlight = false

    /// The periodic check with the tree reads (alive, connected) on the page thread.
    private func tickOffMain() {
        guard !tickReadsInFlight else { return }
        let globalRoot = _documentRoot.unverifiedNode
        let entries: [(UUID, HNode?, HNode?)] = controllers.map {
            ($0.key, $0.value.unverifiedNode, $0.value.documentID.flatMap { pages[$0]?.unverifiedDocument } ?? globalRoot)
        }
        nonisolated(unsafe) let list = entries
        tickReadsInFlight = true
        HostHop.toHost {
            var answers: [UUID: (alive: Bool, connected: Bool)] = [:]
            for (id, node, root) in list {
                guard let node, node.isAlive else { answers[id] = (false, false); continue }
                var connected = false
                if let root {
                    var cursor: HNode? = node
                    var hops = 0
                    while let c = cursor, hops < 4096 {
                        if c == root { connected = true; break }
                        cursor = c.parent
                        hops += 1
                    }
                }
                answers[id] = (true, connected)
            }
            nonisolated(unsafe) let a = answers
            HostHop.toMain { [weak self] in
                guard let self else { return }
                self.tickReadsInFlight = false
                for (id, c) in Array(self.controllers) {
                    guard let known = a[id] else { continue }
                    c.periodicCheck(known: known)
                }
                self.enforceLivePlayerLimit()
                if Self.debug { self.debugTicks += 1; if self.debugTicks % 10 == 0 { self.logFootprint() } }
            }
        }
    }

    @inline(never)
    private func logFootprint() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let mb = kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
        let playing = controllers.values.filter { $0.isActivelyPresenting }.count
        print("[Media] controllers=\(controllers.count) live=\(live.count) presenting=\(playing) footprint=\(String(format: "%.0f", mb))MB")
    }

    /// Backgrounded: every player is paused and released (decoders and buffers go
    /// back to the system); the periodic check recreates the ones still playing.
    private func setAppActive(_ active: Bool) {
        appActive = active
        for c in controllers.values {
            if active { c.periodicCheck() } else { c.releasePlayer() }
        }
    }

    /// Muted playback never takes the audio session away from other apps; audible
    /// playback switches to `.playback` the first time it starts.
    func prepareAudioSession(audible: Bool) {
        let session = AVAudioSession.sharedInstance()
        if audible {
            guard audioSessionMode < 2 else { return }
            audioSessionMode = 2
            try? session.setCategory(.playback, mode: .moviePlayback)
            try? session.setActive(true)
        } else if audioSessionMode == 0 {
            audioSessionMode = 1
            if session.category == .soloAmbient {
                try? session.setCategory(.ambient, options: [.mixWithOthers])
            }
        }
    }

    // MARK: Helpers

    func resolve(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return ImageSourceResolver.resolveURL(from: trimmed, baseURL: baseURL)
    }

    /// `resolve` against the base URL of the element's page (a registered stream page's own, else the current one).
    func resolve(_ raw: String, document: UUID?) -> URL? {
        guard let document, let page = pages[document], let base = page.baseURL else { return resolve(raw) }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return ImageSourceResolver.resolveURL(from: trimmed, baseURL: base)
    }

    func mediaMatches(_ query: String) -> Bool {
        guard let viewport else { return true }
        let queries = CSSParser.parseMediaQueryList(query)
        return queries.isEmpty || queries.contains { $0.matches(viewport) }
    }

    /// Writes the playback area's natural size where `CSSLayoutEngine.replacedIntrinsicSize`
    /// reads an `<img>`'s (the same stamp `noteImageDecoded` writes) and asks for a relayout.
    func stampIntrinsicSize(_ node: HNode, _ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        let w = String(format: "%.2f", size.width)
        let h = String(format: "%.2f", size.height)
        let wKey = RenderRules.intrinsicWidthAttribute
        let hKey = RenderRules.intrinsicHeightAttribute
        guard node.attributes[wKey] != w || node.attributes[hKey] != h else { return }
        node.setAttribute(name: wKey, value: w)
        node.setAttribute(name: hKey, value: h)
        relayout?(node)
    }

    // MARK: JS bridge (`__rnMedia(el, op, arg)`)

    enum OpResult { case number(Double), bool(Bool), string(String), none }

    /// One IDL member of a media element. Read-only members of an element that never
    /// had a controller answer the initial values without creating one (feature probes).
    func perform(_ op: String, node: HNode?, number: Double?, string: String?) -> OpResult {
        if op == "canPlayType" {
            return .string(MediaElementController.canPlayType(string ?? ""))
        }
        guard let node, let tag = node.tagName, tag == "video" || tag == "audio" else { return .none }
        let mutating: Set<String> = ["play", "pause", "load", "srcChanged", "setCurrentTime",
                                     "setMuted", "setVolume", "setPlaybackRate", "setDefaultPlaybackRate"]
        let existing = controllers[node.id]
        guard let c = existing ?? (mutating.contains(op) ? controller(for: node) : nil) else {
            return Self.initialValue(op, node: node)
        }
        switch op {
        case "play": return .number(Double(c.play(gesture: (number ?? 0) != 0)))
        case "pause": c.pause()
        case "load": c.loadMethod()
        case "srcChanged": c.srcAttributeWasSet()
        case "setCurrentTime": c.setCurrentTime(number ?? 0)
        case "setMuted": c.setMuted((number ?? 0) != 0)
        case "setVolume": c.setVolume(number ?? 1)
        case "setPlaybackRate": c.setPlaybackRate(number ?? 1)
        case "setDefaultPlaybackRate": c.setDefaultPlaybackRate(number ?? 1)
        case "paused": return .bool(c.paused)
        case "ended": return .bool(c.ended)
        case "seeking": return .bool(c.seeking)
        case "currentTime": return .number(c.currentTime)
        case "duration": return .number(c.duration)
        case "readyState": return .number(Double(c.readyState))
        case "networkState": return .number(Double(c.networkState))
        case "muted": return .bool(c.muted)
        case "volume": return .number(c.volume)
        case "playbackRate": return .number(c.playbackRate)
        case "defaultPlaybackRate": return .number(c.defaultPlaybackRate)
        case "videoWidth": return .number(c.readyState >= 1 ? Double(c.videoSize.width.rounded()) : 0)
        case "videoHeight": return .number(c.readyState >= 1 ? Double(c.videoSize.height.rounded()) : 0)
        case "currentSrc": return .string(c.currentSrc)
        case "error": return .number(Double(c.errorCode))
        case "buffered": return .string(c.bufferedRanges)
        case "seekable": return .string(c.seekableRanges)
        case "quality": return .string(c.playbackQuality)
        default: return .none
        }
        return .none
    }

    private static func initialValue(_ op: String, node: HNode) -> OpResult {
        switch op {
        case "quality": return .string("0,0")
        case "paused": return .bool(true)
        case "ended", "seeking": return .bool(false)
        case "currentTime", "readyState", "networkState", "videoWidth", "videoHeight", "error":
            return .number(0)
        case "duration": return .number(.nan)
        case "muted": return .bool(node.attributes["muted"] != nil)
        case "volume", "playbackRate", "defaultPlaybackRate": return .number(1)
        case "currentSrc", "buffered", "seekable": return .string("")
        default: return .none
        }
    }
}

// MARK: - Controller

/// A page engine that owns media state. AVFoundation reports observations through this interface.
@MainActor
protocol MediaPlaybackTransport: AnyObject {
    func connected(_ node: HNode)
    func disconnected(_ node: HNode)
    func togglePlayback(_ node: HNode)
    func seek(_ node: HNode, to time: Double)
    func receive(_ update: MediaPlaybackUpdate, from node: HNode, resource: UInt64)
}

nonisolated enum MediaPlaybackUpdate: Sendable {
    case metadata(Double, CGSize, Bool?)
    case failure(Int)
    case ready(enough: Bool)
    case resized(CGSize)
    case waiting
    case stalled
    case time(Double, buffered: [ClosedRange<Double>], seekable: [ClosedRange<Double>])
    case seeked(Double)
    case ended
}

nonisolated struct MediaPlaybackPresentation: Sendable {
    let currentSrc: String
    let networkState: Int
    let readyState: Int
    let duration: Double
    let videoSize: CGSize
    let paused: Bool
    let seeking: Bool
    let ended: Bool
    let muted: Bool
    let volume: Double
    let playbackRate: Double
    let errorCode: Int
}

@MainActor
final class MediaElementController {

    static let networkEmpty = 0, networkIdle = 1, networkLoading = 2, networkNoSource = 3
    static let haveNothing = 0, haveMetadata = 1, haveCurrentData = 2, haveFutureData = 3, haveEnoughData = 4

    let nodeID: UUID
    @HWeakRef private(set) var node: HNode?
    let isVideo: Bool
    private unowned let center: MediaElementCenter
    weak var playbackTransport: (any MediaPlaybackTransport)? {
        didSet {
            if oldValue !== playbackTransport { wasConnected = false }
        }
    }
    private var transportResource: UInt64 = 0
    private var transportRate: Double = 0
    /// The document the element was in when its controller was made: whose network policy applies.
    var documentID: UUID?
    func refusesNetwork(_ url: URL, what: String) -> Bool {
        center.refusesNetwork(url, document: documentID, what: what)
    }

    // IDL-visible state
    private(set) var networkState = 0
    private(set) var readyState = 0
    private(set) var paused = true
    private(set) var seeking = false
    private(set) var errorCode = 0
    private(set) var currentSrc = ""
    private(set) var duration = Double.nan
    private(set) var videoSize = CGSize.zero
    private(set) var muted: Bool
    private(set) var volume = 1.0
    private(set) var playbackRate = 1.0
    private(set) var defaultPlaybackRate = 1.0
    private(set) var showPoster = true
    private(set) var delayingLoadEvent = false

    private var endedPlayback = false
    private var autoplayingFlag = true
    private var officialPosition = 0.0
    private var gestureUnlocked = false
    private var hasAudio: Bool?
    private var sawLoadedData = false
    private var wasConnected = false

    // Resource
    private var generation = 0
    private var lastSrcAttribute: String?
    private var sourceMode = false
    private var pendingSources: [HNode] = []
    @HWeakRef private var currentSourceNode: HNode?
    private var assetURL: URL?
    private var isLocalResource = false
    private var asset: AVURLAsset?
    private var metadataLoaded = false
    private var dataRequested = false
    /// WebKit's `m_havePreparedToPlay`: the `load()` method ran (see `loadMethod`).
    private var preparedToPlay = false
    private var suspendedBeforeMetadata = false
    private var tempFile: URL?

    // Playback
    private(set) var player: AVPlayer?
    private var item: AVPlayerItem?
    private var cancellables = Set<AnyCancellable>()
    private var notificationTokens: [NSObjectProtocol] = []
    private var timeObserver: Any?
    private var nativeSuspended = false
    private var suspendedTicks = 0
    private var hasRendered = false
    private var pendingSeek: Double?
    private var seekGeneration = 0
    private let views = NSHashTable<MediaElementView>.weakObjects()
    var posterSize: CGSize? {
        didSet { if videoSize == .zero { stampIntrinsicSize() } }
    }

    init(node: HNode, center: MediaElementCenter) {
        self.nodeID = node.id
        self.node = node
        self.isVideo = node.tagName == "video"
        self.center = center
        // HTML: the muted IDL attribute starts as the presence of the content attribute.
        self.muted = node.attributes["muted"] != nil
    }

    // MARK: Attributes

    private func attr(_ name: String) -> String? { node?.attributes[name] }
    var loop: Bool { attr("loop") != nil }
    private var autoplayAttribute: Bool { attr("autoplay") != nil }
    private var preloadNone: Bool { attr("preload")?.trimmingCharacters(in: .whitespaces).lowercased() == "none" }
    var ended: Bool { endedPlayback && !loop }

    /// Safari: muted (or silent) media may play without a user gesture.
    private var mayPlayWithoutGesture: Bool { muted || gestureUnlocked || hasAudio == false }
    private var autoplayEligible: Bool {
        autoplayAttribute && autoplayingFlag && paused && mayPlayWithoutGesture
    }
    var isActivelyPresenting: Bool { !paused && !nativeSuspended && player != nil }
    /// The player delivered what the element was waiting for (or failed).
    var isEvictable: Bool { errorCode != 0 || readyState >= Self.haveFutureData && !seeking }
    /// Something needs frames/data: playing, autoplay pending, or a seek waiting.
    private var wantsPlayer: Bool { !paused || autoplayEligible || pendingSeek != nil }

    // MARK: Views

    func attach(_ view: MediaElementView) {
        views.add(view)
        view.playerDidChange(player)
    }

    func detach(_ view: MediaElementView) {
        views.remove(view)
    }

    private func refreshViews() {
        for v in views.allObjects { v.controllerStateDidChange() }
    }

    // MARK: DOM hooks

    /// The element is in the rendered / parsed document: start resource selection the
    /// first time, reload when `src` changed since we last looked (a patch after
    /// `setAttribute('src', …)`), pick up `<source>` children inserted later.
    func noteConnected() {
        if let playbackTransport {
            guard center.isScriptsReady(documentID), !wasConnected, let node, center.isConnected(node, document: documentID) else { return }
            wasConnected = true
            playbackTransport.connected(node)
            return
        }
        if let node, center.isConnected(node, document: documentID) {
            wasConnected = true
        }
        guard center.isScriptsReady(documentID) else { return }
        let src = attr("src")
        if let src, src != lastSrcAttribute {
            invokeLoad()
        } else if networkState == Self.networkEmpty, hasSourceChild {
            selectResource()
        }
    }

    /// `el.src = …` (HTML: setting `src` always runs the load algorithm).
    func srcAttributeWasSet() {
        invokeLoad()
    }

    private var hasSourceChild: Bool {
        node?.childElements.contains { $0.tagName == "source" } ?? false
    }

    private func queue(_ type: String, at target: HNode? = nil) {
        guard let target = target ?? node else { return }
        center.enqueue(type, at: target)
    }

    private func setDelaying(_ value: Bool) {
        if value {
            delayingLoadEvent = true
            return
        }
        center.enqueueAction { [weak self] in
            guard let self else { return }
            self.delayingLoadEvent = false
            self.center.loadEventDelayMayHaveCleared()
        }
    }

    // MARK: Load algorithm (HTML §4.8.11.4)

    /// The `load()` method (not the `src` attribute path): the load algorithm, then WebKit's `prepareToPlay()`
    /// (`HTMLMediaElement::load` → `prepareForLoad`, `loadInternal`, `prepareToPlay`). An explicit `load()` asks for
    /// data whatever `preload` says: HTML's resource fetch for `preload=none` is "suspend, then wait for an
    /// implementation-defined event", and in WebKit `load()` is that event. Measured on WKWebView (Safari policy),
    /// `preload=none` + `load()`: abort, emptied, loadstart, suspend, durationchange, resize, loadedmetadata,
    /// loadeddata, suspend, canplay, canplaythrough — so a product site's InlineMedia (`load()`, then `play()` on
    /// `canplay`) reaches `playing` (RendererMediaTest row v5).
    func loadMethod() {
        invokeLoad()
        preparedToPlay = true
        dataRequested = true
    }

    func invokeLoad() {
        generation += 1
        lastSrcAttribute = attr("src")
        if networkState == Self.networkLoading || networkState == Self.networkIdle { queue("abort") }
        if networkState != Self.networkEmpty {
            queue("emptied")
            releasePlayer(permanently: true)
            asset = nil
            metadataLoaded = false
            readyState = Self.haveNothing
            paused = true
            seeking = false
            if officialPosition != 0 {
                officialPosition = 0
                queue("timeupdate")
            }
            duration = .nan
            videoSize = .zero
        }
        playbackRate = defaultPlaybackRate
        errorCode = 0
        autoplayingFlag = true
        endedPlayback = false
        sawLoadedData = false
        dataRequested = false
        preparedToPlay = false
        suspendedBeforeMetadata = false
        hasAudio = nil
        selectResource()
        refreshViews()
    }

    /// Resource selection, up to "await a stable state".
    private func selectResource() {
        networkState = Self.networkNoSource
        showPoster = true
        setDelaying(true)
        let gen = generation
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                self.selectResourceStable()
            }
        }
    }

    private func selectResourceStable() {
        guard let node else { return }
        if let src = node.attributes["src"] {
            sourceMode = false
            lastSrcAttribute = src
            networkState = Self.networkLoading
            queue("loadstart")
            guard let url = center.resolve(src, document: documentID) else {
                mediaSourceFailed()
                return
            }
            currentSrc = url.absoluteString
            fetch(url)
        } else if hasSourceChild {
            sourceMode = true
            networkState = Self.networkLoading
            queue("loadstart")
            pendingSources = node.childElements.filter { $0.tagName == "source" }
            tryNextSource()
        } else {
            networkState = Self.networkEmpty
            setDelaying(false)
        }
    }

    private func tryNextSource() {
        while !pendingSources.isEmpty {
            let source = pendingSources.removeFirst()
            guard let src = source.attributes["src"], let url = center.resolve(src, document: documentID) else {
                queue("error", at: source)
                continue
            }
            if let type = source.attributes["type"]?.trimmingCharacters(in: .whitespaces), !type.isEmpty,
               Self.canPlayType(type).isEmpty {
                queue("error", at: source)
                continue
            }
            if let media = source.attributes["media"]?.trimmingCharacters(in: .whitespaces), !media.isEmpty,
               !center.mediaMatches(media) {
                queue("error", at: source)
                continue
            }
            currentSourceNode = source
            currentSrc = url.absoluteString
            fetch(url)
            return
        }
        // No candidate left: wait for a new <source> (no error at the media element).
        networkState = Self.networkNoSource
        showPoster = true
        setDelaying(false)
    }

    private func fetchFailed() {
        if sourceMode {
            if let source = currentSourceNode { queue("error", at: source) }
            currentSourceNode = nil
            tryNextSource()
        } else {
            mediaSourceFailed()
        }
    }

    /// "Dedicated media source failure steps": MEDIA_ERR_SRC_NOT_SUPPORTED. The JS
    /// dispatcher rejects pending play() promises with NotSupportedError after `error`.
    private func mediaSourceFailed() {
        errorCode = 4
        networkState = Self.networkNoSource
        showPoster = true
        queue("error")
        setDelaying(false)
        refreshViews()
    }

    // MARK: Resource fetch

    private func fetch(_ url: URL) {
        if MediaElementCenter.debug {
            // host + the query items that say what a streaming URL is (a video CDN: itag/mime/clen).
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let keys = ["itag", "mime", "clen", "dur", "c"]
            let tags = items.filter { keys.contains($0.name) }.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: " ")
            print("[Media] fetch \(MediaElementCenter.label(node)) \(url.scheme ?? "")://\(url.host ?? "") \(tags) …\(url.absoluteString.suffix(60))")
        }
        if refusesNetwork(url, what: "source of \(MediaElementCenter.label(node))") {
            // The page's network policy: a failed load, as Safari reports a blocked one (no request is made).
            fetchFailed()
            return
        }
        assetURL = url
        if preloadNone && !autoplayAttribute && (!dataRequested || preparedToPlay) {
            // Resource fetch, preload=none: NETWORK_IDLE + suspend, then wait for the
            // implementation-defined event. After `load()` (prepareToPlay) that event has
            // already happened: WebKit still fires this suspend, then resumes at once.
            networkState = Self.networkIdle
            suspendedBeforeMetadata = true
            queue("suspend")
            setDelaying(false)
            if !dataRequested { return }
        }
        loadMetadata()
    }

    private func loadMetadata() {
        suspendedBeforeMetadata = false
        guard let url = assetURL else { return }
        networkState = Self.networkLoading
        guard let playable = playableURL(for: url) else {
            reportTransportFailure(code: 4)
            return
        }
        isLocalResource = playable.isFileURL
        let asset = AVURLAsset(url: playable)
        self.asset = asset
        let gen = generation
        let video = isVideo
        Task { @MainActor [weak self] in
            do {
                let (time, tracks) = try await asset.load(.duration, .tracks)
                var size = CGSize.zero
                var audio = false
                for track in tracks {
                    if track.mediaType == .audio { audio = true }
                    if video, track.mediaType == .video, size == .zero {
                        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
                        let r = CGRect(origin: .zero, size: natural).applying(transform)
                        size = CGSize(width: abs(r.width), height: abs(r.height))
                    }
                }
                let isPlayable = try await asset.load(.isPlayable)
                guard let self, self.generation == gen else { return }
                guard isPlayable else { self.reportTransportFailure(code: 4); return }
                let seconds: Double
                if time.isIndefinite { seconds = .infinity }
                else { seconds = CMTimeGetSeconds(time) }
                self.metadataArrived(duration: seconds.isNaN ? .infinity : seconds, size: size,
                                     hasAudio: tracks.isEmpty ? nil : audio)
            } catch {
                guard let self, self.generation == gen else { return }
                self.reportTransportFailure(code: 4)
            }
        }
    }

    /// AVFoundation cannot open `data:` URLs: small inline media (feature probes) go
    /// through a temporary file, as do Blob `blob:` URLs; a MediaSource `blob:` is not supported.
    private func playableURL(for url: URL) -> URL? {
        switch url.scheme?.lowercased() {
        case "data":
            guard let data = RenderImagePipeline.decodeDataURL(url.absoluteString) else { return nil }
            let lower = url.absoluteString.prefix(40).lowercased()
            let ext = lower.contains("audio/mpeg") ? "mp3" : (lower.contains("quicktime") ? "mov" : "mp4")
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("rn-media-\(UUID().uuidString).\(ext)")
            do { try data.write(to: file) } catch { return nil }
            if let old = tempFile { try? FileManager.default.removeItem(at: old) }
            tempFile = file
            return file
        case "blob":
            // A Blob's bytes from the blob URL store (`URL.createObjectURL(new Blob([...]))`) play from a temporary file,
            // as data: does; a MediaSource URL has no store entry and stays unsupported (2026-12-25).
            // `HYDRADOM_BLOB_MEDIA_LEGACY=1` = every blob: URL unsupported (old).
            guard ProcessInfo.processInfo.environment["HYDRADOM_BLOB_MEDIA_LEGACY"] != "1",
                  let entry = BlobURLStore.resolve(url), !entry.bytes.isEmpty else { return nil }
            let type = entry.type.lowercased()
            let ext = type.contains("mpeg") || type.contains("mp3") ? "mp3" : type.contains("quicktime") ? "mov"
                : type.contains("wav") ? "wav" : type.contains("aac") ? "aac" : type.contains("m4a") || type == "audio/mp4" ? "m4a" : "mp4"
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("rn-media-\(UUID().uuidString).\(ext)")
            do { try entry.bytes.write(to: file) } catch { return nil }
            if let old = tempFile { try? FileManager.default.removeItem(at: old) }
            tempFile = file
            if ProcessInfo.processInfo.environment["HYDRADOM_BLOB_MEDIA_DEBUG"] == "1" {
                print("[BlobMedia] \(url.absoluteString) -> \(file.lastPathComponent) type=\(type) bytes=\(entry.bytes.count)")
            }
            return file
        default:
            return url
        }
    }

    private func metadataArrived(duration seconds: Double, size: CGSize, hasAudio audio: Bool?) {
        metadataLoaded = true
        hasAudio = audio
        if playbackTransport != nil {
            deliver(.metadata(seconds, size, audio))
            return
        }
        if !(seconds == duration) {
            duration = seconds
            queue("durationchange")
        }
        if isVideo, size.width > 0, size.height > 0 {
            videoSize = size
            queue("resize")
            stampIntrinsicSize()
        }
        readyState = Self.haveMetadata
        queue("loadedmetadata")
        refreshViews()
        if dataRequested || !paused || autoplayEligible {
            startPlayer()
        } else {
            networkState = Self.networkIdle
            queue("suspend")
            setDelaying(false)
        }
    }

    private func stampIntrinsicSize() {
        guard isVideo, let node else { return }
        let size = videoSize.width > 0 ? videoSize : (posterSize ?? .zero)
        center.stampIntrinsicSize(node, size)
    }

    // MARK: Player

    private func startPlayer() {
        guard player == nil, let asset else { return }
        if MediaElementCenter.debug { print("[Media] player+ \(MediaElementCenter.label(node)) \(currentSrc.suffix(80))") }
        if playbackTransport == nil { networkState = Self.networkLoading }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10
        let player = AVPlayer(playerItem: item)
        player.isMuted = muted
        player.volume = Float(volume)
        player.automaticallyWaitsToMinimizeStalling = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.actionAtItemEnd = .pause
        self.item = item
        self.player = player
        hasRendered = false
        center.prepareAudioSession(audible: false)

        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                MainActor.assumeIsolated {
                    guard let self, let item, self.item === item else { return }
                    self.itemStatusChanged(status)
                }
            }
            .store(in: &cancellables)
        item.publisher(for: \.isPlaybackLikelyToKeepUp)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                MainActor.assumeIsolated {
                    guard let self, let item, self.item === item else { return }
                    self.advanceReadiness()
                }
            }
            .store(in: &cancellables)
        item.publisher(for: \.presentationSize)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] size in
                MainActor.assumeIsolated {
                    guard let self, let item, self.item === item else { return }
                    self.presentationSizeChanged(size)
                }
            }
            .store(in: &cancellables)
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] status in
                MainActor.assumeIsolated {
                    guard let self, let player, self.player === player else { return }
                    self.timeControlChanged(status)
                }
            }
            .store(in: &cancellables)

        let nc = NotificationCenter.default
        notificationTokens.append(nc.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                 object: item, queue: .main) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.item === item else { return }
                self.didReachEnd()
            }
        })
        notificationTokens.append(nc.addObserver(forName: AVPlayerItem.playbackStalledNotification,
                                                 object: item, queue: .main) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.item === item else { return }
                if self.playbackTransport != nil { self.deliver(.stalled) }
                else { self.queue("stalled") }
            }
        })
        notificationTokens.append(nc.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                 object: item, queue: .main) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.item === item else { return }
                self.reportTransportFailure(code: 2)
            }
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4),
                                                      queue: .main) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                guard let self, let player, self.player === player else { return }
                self.periodicTime()
            }
        }
        for v in views.allObjects { v.playerDidChange(player) }
        nativeSuspended = shouldSuspendNatively
        center.noteLive(self)
    }

    /// Drops the AVPlayer (LRU eviction, removal, navigation). The IDL state is kept;
    /// the next playback recreates it at the same position without new events.
    func releasePlayer(permanently: Bool = false) {
        guard let player else { return }
        if MediaElementCenter.debug { print("[Media] player- \(MediaElementCenter.label(node)) at \(officialPosition)") }
        if !permanently, let item, item.status == .readyToPlay {
            let t = CMTimeGetSeconds(player.currentTime())
            if t.isFinite, !seeking { officialPosition = t }
        }
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        cancellables.removeAll()
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }
        notificationTokens.removeAll()
        player.replaceCurrentItem(with: nil)
        self.player = nil
        self.item = nil
        for v in views.allObjects { v.playerDidChange(nil) }
        center.noteReleased(self)
    }

    func shutdown() {
        generation += 1
        if playbackTransport != nil { asset?.cancelLoading() }
        releasePlayer(permanently: true)
        asset = nil
        if let tempFile { try? FileManager.default.removeItem(at: tempFile) }
        tempFile = nil
        delayingLoadEvent = false
    }

    private func itemStatusChanged(_ status: AVPlayerItem.Status) {
        switch status {
        case .readyToPlay:
            if let target = pendingSeek {
                pendingSeek = nil
                performNativeSeek(to: target)
            } else if officialPosition > 0, let player,
                      abs(CMTimeGetSeconds(player.currentTime()) - officialPosition) > 0.05 {
                // A recreated (evicted) player resumes where the element was.
                player.seek(to: CMTime(seconds: officialPosition, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
            }
            advanceReadiness()
        case .failed:
            reportTransportFailure(code: metadataLoaded ? 3 : 4)
        default:
            break
        }
    }

    private func playbackFailed(code: Int) {
        if readyState < Self.haveMetadata {
            fetchFailed()
            return
        }
        // Network / decode error after metadata: MEDIA_ERR_NETWORK / MEDIA_ERR_DECODE.
        errorCode = code
        networkState = Self.networkIdle
        queue("error")
        releasePlayer(permanently: true)
        setDelaying(false)
    }

    /// Readiness past HAVE_CURRENT_DATA, in WebKit's order: canplay (+ playing when not
    /// paused), then canplaythrough, then autoplay's play + playing.
    private func advanceReadiness() {
        guard let item, item.status == .readyToPlay else { return }
        if playbackTransport != nil {
            deliver(.ready(enough: isLocalResource || item.isPlaybackLikelyToKeepUp || item.isPlaybackBufferFull))
            applyRate()
            return
        }
        // HAVE_CURRENT_DATA first (whichever KVO delivery gets here first).
        if readyState < Self.haveCurrentData {
            readyState = Self.haveCurrentData
        }
        if !sawLoadedData {
            sawLoadedData = true
            queue("loadeddata")
            setDelaying(false)
            if preparedToPlay, paused, !autoplayEligible, networkState == Self.networkLoading {
                // Prepared by `load()` but not playing: WebKit stops buffering after the
                // first frame (NETWORK_IDLE + suspend) and then reports canplay.
                networkState = Self.networkIdle
                queue("suspend")
            }
        }
        let enough = isLocalResource || item.isPlaybackLikelyToKeepUp || item.isPlaybackBufferFull
        if readyState < Self.haveFutureData {
            readyState = Self.haveFutureData
            queue("canplay")
            if !paused { queue("playing") }
        }
        if enough, readyState < Self.haveEnoughData {
            readyState = Self.haveEnoughData
            queue("canplaythrough")
            if autoplayEligible {
                paused = false
                showPoster = false
                queue("play")
                queue("playing")
            }
        }
        if readyState >= Self.haveEnoughData, networkState == Self.networkLoading, isLocalResource {
            networkState = Self.networkIdle
        }
        applyRate()
        refreshViews()
        center.enforceLivePlayerLimit()
    }

    private func presentationSizeChanged(_ size: CGSize) {
        guard isVideo, size.width > 0, size.height > 0, size != videoSize else { return }
        if playbackTransport != nil {
            deliver(.resized(size))
            return
        }
        let had = videoSize != .zero
        videoSize = size
        if readyState > Self.haveNothing, had { queue("resize") }
        stampIntrinsicSize()
        refreshViews()
    }

    private func timeControlChanged(_ status: AVPlayer.TimeControlStatus) {
        switch status {
        case .playing:
            hasRendered = true
            if readyState < Self.haveFutureData { advanceReadiness() }
        case .waitingToPlayAtSpecifiedRate:
            // Buffer underrun while playing: HAVE_CURRENT_DATA + `waiting`.
            guard hasRendered, !paused, !seeking,
                  player?.reasonForWaitingToPlay == .toMinimizeStalls,
                  readyState >= Self.haveFutureData else { return }
            if playbackTransport != nil {
                deliver(.waiting)
                return
            }
            readyState = Self.haveCurrentData
            queue("waiting")
        default:
            break
        }
    }

    private func periodicTime() {
        guard let player, player.rate != 0, !paused, !seeking else { return }
        if playbackTransport != nil, let item {
            let time = CMTimeGetSeconds(player.currentTime())
            if time.isFinite { deliver(.time(time, buffered: Self.timeRanges(item.loadedTimeRanges),
                                             seekable: Self.timeRanges(item.seekableTimeRanges))) }
            for v in views.allObjects { v.controllerTimeDidChange() }
            return
        }
        queue("timeupdate")
        for v in views.allObjects { v.controllerTimeDidChange() }
    }

    /// Native rate from the IDL state, visibility and app state.
    func applyRate() {
        guard let player else { return }
        if playbackTransport != nil {
            let rate = center.appActive && !nativeSuspended ? Float(transportRate) : 0
            if rate != 0 {
                if !muted, hasAudio != false { center.prepareAudioSession(audible: true) }
                center.noteActive(self)
            }
            if player.rate != rate { player.rate = rate }
            return
        }
        let run = !paused && readyState >= Self.haveFutureData && !endedPlayback
            && center.appActive && !nativeSuspended
        if run {
            if !muted, hasAudio != false { center.prepareAudioSession(audible: true) }
            if player.rate != Float(playbackRate) { player.rate = Float(playbackRate) }
            center.noteActive(self)
        } else if player.rate != 0 {
            player.pause()
        }
    }

    private func ensurePlayerForPlayback() {
        if suspendedBeforeMetadata {
            loadMetadata()
        } else if metadataLoaded, player == nil {
            startPlayer()
        }
    }

    // MARK: Playing / pausing / seeking

    /// Internal play steps. 0: the promise waits for `playing`; 1: resolve now;
    /// 2: NotAllowedError; 3: NotSupportedError.
    func play(gesture: Bool) -> Int {
        if gesture { gestureUnlocked = true }
        if MediaElementCenter.debug {
            print("[Media] play() \(MediaElementCenter.label(node)) gesture=\(gesture) muted=\(muted) unlocked=\(gestureUnlocked) allowed=\(mayPlayWithoutGesture)")
        }
        guard mayPlayWithoutGesture else { return 2 }
        if errorCode == 4 { return 3 }
        if networkState == Self.networkEmpty { selectResource() }
        dataRequested = true
        ensurePlayerForPlayback()
        if endedPlayback { seekInternal(0) }
        var code = 0
        if paused {
            paused = false
            showPoster = false
            queue("play")
            if readyState <= Self.haveCurrentData {
                queue("waiting")
            } else {
                queue("playing")
            }
        } else if readyState >= Self.haveFutureData {
            code = 1
        }
        autoplayingFlag = false
        applyRate()
        refreshViews()
        return code
    }

    /// A tap on the native controls: a user gesture.
    func userTogglePlayback() {
        if let playbackTransport, let node { playbackTransport.togglePlayback(node); return }
        if paused { _ = play(gesture: true) } else { pause() }
    }

    func pause() {
        if networkState == Self.networkEmpty { selectResource() }
        autoplayingFlag = false
        if !paused {
            officialPosition = currentTime
            paused = true
            queue("timeupdate")
            queue("pause")
        }
        applyRate()
        refreshViews()
    }

    var currentTime: Double {
        if seeking { return officialPosition }
        if let player, let item, item.status == .readyToPlay {
            let t = CMTimeGetSeconds(player.currentTime())
            if t.isFinite { return max(0, t) }
        }
        return officialPosition
    }

    func setCurrentTime(_ t: Double) {
        if let playbackTransport, let node { playbackTransport.seek(node, to: t); return }
        guard t.isFinite else { return }
        if readyState == Self.haveNothing {
            officialPosition = max(0, t)   // the default playback start position
            return
        }
        seekInternal(t)
    }

    /// HTML "seek": `seeking` now, the `seeking` event, then (when the native seek
    /// lands) timeupdate + seeked.
    private func seekInternal(_ t: Double) {
        var target = max(0, t)
        if duration.isFinite { target = min(target, duration) }
        showPoster = false
        seeking = true
        endedPlayback = false
        officialPosition = target
        queue("seeking")
        dataRequested = true
        if player != nil, item?.status == .readyToPlay {
            performNativeSeek(to: target)
        } else {
            pendingSeek = target
            ensurePlayerForPlayback()
        }
        refreshViews()
    }

    private func performNativeSeek(to target: Double) {
        guard let player else { return }
        seekGeneration += 1
        let sg = seekGeneration
        hasRendered = false
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.seekCompleted(sg) }
            }
        }
    }

    private func seekCompleted(_ sg: Int) {
        guard sg == seekGeneration else { return }
        if playbackTransport != nil {
            let actual = player.map { CMTimeGetSeconds($0.currentTime()) } ?? .nan
            deliver(.seeked(actual))
            return
        }
        guard seeking else { return }
        seeking = false
        queue("timeupdate")
        queue("seeked")
        applyRate()
        refreshViews()
    }

    private func didReachEnd() {
        if playbackTransport != nil {
            deliver(.ended)
            return
        }
        if loop {
            seekInternal(0)
            return
        }
        endedPlayback = true
        if duration.isFinite { officialPosition = duration }
        queue("timeupdate")
        if !paused {
            paused = true
            queue("pause")
        }
        queue("ended")
        applyRate()
        refreshViews()
    }

    // MARK: Volume / rate

    func setMuted(_ value: Bool) {
        if MediaElementCenter.debug { print("[Media] setMuted \(MediaElementCenter.label(node)) \(muted) -> \(value)") }
        guard value != muted else { return }
        muted = value
        player?.isMuted = value
        queue("volumechange")
        applyRate()
    }

    func setVolume(_ value: Double) {
        guard value.isFinite, value != volume else { return }
        volume = max(0, min(1, value))
        player?.volume = Float(volume)
        queue("volumechange")
    }

    func setPlaybackRate(_ rate: Double) {
        guard rate.isFinite, rate != playbackRate else { return }
        playbackRate = rate
        queue("ratechange")
        applyRate()
    }

    func setDefaultPlaybackRate(_ rate: Double) {
        guard rate.isFinite, rate != defaultPlaybackRate else { return }
        defaultPlaybackRate = rate
        queue("ratechange")
    }

    // MARK: Time ranges ("s,e;s,e")

    var bufferedRanges: String {
        guard let item else {
            return readyState >= Self.haveEnoughData && isLocalResource && duration.isFinite
                ? "0,\(duration)" : ""
        }
        return Self.encode(item.loadedTimeRanges)
    }

    var seekableRanges: String {
        if let item, !item.seekableTimeRanges.isEmpty { return Self.encode(item.seekableTimeRanges) }
        return readyState >= Self.haveMetadata && duration.isFinite ? "0,\(duration)" : ""
    }

    private static func encode(_ ranges: [NSValue]) -> String {
        ranges.compactMap { value -> String? in
            let r = value.timeRangeValue
            let s = CMTimeGetSeconds(r.start), e = CMTimeGetSeconds(CMTimeRangeGetEnd(r))
            guard s.isFinite, e.isFinite else { return nil }
            return "\(s),\(e)"
        }.joined(separator: ";")
    }

    // MARK: Periodic check (removal, visibility, eviction recovery)

    /// The element without the tree's liveness check (`HWeakRef.unverifiedNode`; no lock on main).
    var unverifiedNode: HNode? { _node.unverifiedNode }

    /// `known`: the element's liveness and connection, read on the page thread (`MediaElementCenter.tickOffMain`).
    func periodicCheck(known: (alive: Bool, connected: Bool)? = nil) {
        guard let node = known == nil ? node : (known!.alive ? unverifiedNode : nil) else { shutdown(); return }
        let connected = known?.connected ?? center.isConnected(node, document: documentID)
        if let playbackTransport {
            if wasConnected && !connected {
                wasConnected = false
                playbackTransport.disconnected(node)
            } else if connected && !wasConnected {
                noteConnected()
            }
            let suspend = shouldSuspendNatively
            if suspend != nativeSuspended { nativeSuspended = suspend; applyRate() }
            suspendedTicks = suspend ? suspendedTicks + 1 : 0
            if suspendedTicks > 20, player != nil, isEvictable { releasePlayer() }
            if player == nil, transportRate != 0, !nativeSuspended, center.hasRoomForPlayer { startPlayer() }
            return
        }
        if connected { wasConnected = true }
        if wasConnected && !connected {
            // HTML: a media element removed from its document is paused.
            if !paused { pause() }
            if player != nil { releasePlayer() }
            return
        }
        let suspend = shouldSuspendNatively
        if suspend != nativeSuspended {
            if MediaElementCenter.debug { print("[Media] \(suspend ? "suspend" : "resume") \(MediaElementCenter.label(node))") }
            nativeSuspended = suspend
            applyRate()
        }
        // Hidden for ~10 s (display:none, scrolled far away): give the decoder back.
        suspendedTicks = suspend ? suspendedTicks + 1 : 0
        if suspendedTicks > 20, player != nil, isEvictable { releasePlayer() }
        if wantsPlayer, !suspend || !isEvictable, center.appActive, center.hasRoomForPlayer,
           player == nil, metadataLoaded, errorCode == 0 {
            startPlayer()
        }
    }

    /// WebKit pauses muted video that is not visible (display:none, off screen) and
    /// resumes it when it shows again; the page does not see it.
    private var shouldSuspendNatively: Bool {
        guard isVideo, muted || hasAudio == false else { return false }
        return !views.allObjects.contains { $0.isOnScreen }
    }

    // MARK: canPlayType (HTML §4.8.11.3)

    /// HTML §4.8.11.3; the table is `MediaTypeSupport` (shared with the watch).
    static func canPlayType(_ raw: String) -> String { MediaTypeSupport.canPlayType(raw) }

    // MARK: Externally driven playback

    func loadTransportResource(_ url: URL, resource: UInt64) {
        resetTransportResource(resource)
        assetURL = url
        loadMetadata()
    }

    func startTransportPlayer() { startPlayer() }

    func releaseTransportResource(_ resource: UInt64) {
        resetTransportResource(resource)
        center.loadEventDelayMayHaveCleared()
    }

    private func resetTransportResource(_ resource: UInt64) {
        transportResource = resource
        transportRate = 0
        seekGeneration += 1
        shutdown()
        assetURL = nil
        metadataLoaded = false
        hasAudio = nil
        pendingSeek = nil
        officialPosition = 0
    }

    func updateTransportRate(_ rate: Double) {
        transportRate = rate
        if rate != 0, player == nil { startPlayer() }
        applyRate()
    }

    func seekTransportPlayer(to time: Double) {
        if player == nil { startPlayer() }
        if item?.status == .readyToPlay { performNativeSeek(to: time) }
        else { pendingSeek = time }
    }

    func updateTransportPresentation(_ state: MediaPlaybackPresentation) {
        currentSrc = state.currentSrc
        networkState = state.networkState
        readyState = state.readyState
        duration = state.duration
        paused = state.paused
        seeking = state.seeking
        endedPlayback = state.ended
        muted = state.muted
        volume = state.volume
        playbackRate = state.playbackRate
        errorCode = state.errorCode
        if readyState == Self.haveNothing, paused { showPoster = true }
        if !paused || seeking { showPoster = false }
        if videoSize != state.videoSize { videoSize = state.videoSize; stampIntrinsicSize() }
        player?.isMuted = muted
        player?.volume = Float(volume)
        let delaying = networkState == Self.networkLoading && readyState < Self.haveCurrentData
            && (node.map { center.isConnected($0, document: documentID) } ?? false)
        if delayingLoadEvent != delaying {
            delayingLoadEvent = delaying
            if !delaying { center.loadEventDelayMayHaveCleared() }
        }
        refreshViews()
    }

    private func reportTransportFailure(code: Int) {
        if playbackTransport != nil { deliver(.failure(code)) }
        else if code == 4 { fetchFailed() }
        else { playbackFailed(code: code) }
    }

    private func deliver(_ update: MediaPlaybackUpdate) {
        guard let node = MediaElementCenter.mainTreeReadsLegacy ? self.node : unverifiedNode else { return }
        playbackTransport?.receive(update, from: node, resource: transportResource)
    }

    private static func timeRanges(_ values: [NSValue]) -> [ClosedRange<Double>] {
        values.compactMap { value in
            let start = CMTimeGetSeconds(value.timeRangeValue.start)
            let end = CMTimeGetSeconds(CMTimeRangeGetEnd(value.timeRangeValue))
            return start.isFinite && end.isFinite && end >= start ? start...end : nil
        }
    }
}

// MARK: - View

/// The box a `<video>` (or an `<audio controls>`) paints: the frames through an
/// AVPlayerLayer on a plain view (no view controller), placed by `object-fit` /
/// `object-position` inside the element box; the poster while the element shows it;
/// optional native controls inside the box.
final class MediaElementView: UIView {

    let isVideo: Bool
    private(set) weak var controller: MediaElementController?

    var objectFit: CSSObjectFit = .contain { didSet { if oldValue != objectFit { setNeedsLayout() } } }
    var objectPosition = CSSBackgroundPosition() { didSet { setNeedsLayout() } }
    var showsControls = false {
        didSet {
            guard oldValue != showsControls else { return }
            updateControls()
        }
    }

    private let playerLayer = AVPlayerLayer()
    private let posterView = UIImageView()
    private var controlsBar: MediaControlsBar?
    private var posterURL: URL?
    private var readyObservation: NSKeyValueObservation?

    init(isVideo: Bool) {
        self.isVideo = isVideo
        super.init(frame: .zero)
        clipsToBounds = true
        if isVideo {
            playerLayer.videoGravity = .resize
            layer.addSublayer(playerLayer)
            posterView.contentMode = .scaleToFill
            posterView.isHidden = true
            posterView.isUserInteractionEnabled = false
            addSubview(posterView)
            readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.new]) { @Sendable [weak self] _, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.controllerStateDidChange() }
                }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        readyObservation?.invalidate()
    }

    func attach(_ controller: MediaElementController) {
        if self.controller !== controller {
            self.controller?.detach(self)
            self.controller = controller
            controller.attach(self)
        }
        controllerStateDidChange()
    }

    func playerDidChange(_ player: AVPlayer?) {
        guard isVideo, playerLayer.player !== player else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.player = player
        CATransaction.commit()
        controllerStateDidChange()
    }

    /// `poster` (resolved URL, nil for none). Loads it once per URL.
    func setPoster(_ url: URL?) {
        guard isVideo, url != posterURL else { return }
        posterURL = url
        posterView.image = nil
        guard let url else { controllerStateDidChange(); return }
        // The element's page's policy; no controller (its document unknown) is refused while any page has one.
        if MediaElementCenter.shared.refusesNetwork(url, document: controller?.documentID, what: "poster") {
            controllerStateDidChange(); return
        }
        ImagePaintTracker.task { [weak self] in
            let image = await RenderImagePipeline.shared.loadImage(url: url)
            guard let self, self.posterURL == url, let image else { return }
            self.posterView.image = image
            self.controller?.posterSize = image.size
            self.setNeedsLayout()
            self.controllerStateDidChange()
        }
    }

    func controllerStateDidChange() {
        guard let controller else { return }
        if isVideo {
            // The poster frame is shown while the element "shows the poster", and until
            // the first video frame is actually on screen (no black flash).
            let frameReady = playerLayer.player != nil && playerLayer.isReadyForDisplay
            posterView.isHidden = posterView.image == nil || (!controller.showPoster && frameReady)
        }
        controlsBar?.update(paused: controller.paused, current: controller.currentTime,
                            duration: controller.duration)
        setNeedsLayout()
    }

    func controllerTimeDidChange() {
        guard let controller, let controlsBar else { return }
        controlsBar.update(paused: controller.paused, current: controller.currentTime,
                           duration: controller.duration)
    }

    private func updateControls() {
        if showsControls, controlsBar == nil {
            let bar = MediaControlsBar(compact: !isVideo)
            bar.onPlayPause = { [weak self] in
                self?.controller?.userTogglePlayback()
            }
            bar.onSeek = { [weak self] fraction in
                guard let c = self?.controller, c.duration.isFinite else { return }
                c.setCurrentTime(fraction * c.duration)
            }
            addSubview(bar)
            controlsBar = bar
        } else if !showsControls {
            controlsBar?.removeFromSuperview()
            controlsBar = nil
        }
        controllerStateDidChange()
    }

    /// HydraDOM (2026-12-25): the view takes no touches there (it sits under the Metal view), so the page view hands
    /// a tap here first. `p` in this view's coordinates; true when the controls bar took it (play / pause, seek).
    func controlsTap(at p: CGPoint) -> Bool {
        guard let bar = controlsBar, !bar.isHidden, bar.frame.contains(p) else { return false }
        bar.tap(at: convert(p, to: bar))
        return true
    }

    /// Visible in a window, not hidden, and within (or near) the window's bounds.
    var isOnScreen: Bool {
        guard let window, !isHidden, alpha > 0.01, bounds.width > 0, bounds.height > 0 else { return false }
        var v: UIView? = superview
        var hops = 0
        while let current = v, hops < 200 {
            if current.isHidden || current.alpha <= 0.01 { return false }
            v = current.superview
            hops += 1
        }
        let r = convert(bounds, to: window)
        let margin = window.bounds.height * 0.25
        return r.intersects(window.bounds.insetBy(dx: 0, dy: -margin))
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { controllerStateDidChange() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isVideo {
            if let size = controller?.videoSize, size.width > 0, size.height > 0 {
                playerLayer.frame = fittedRect(natural: size)
            } else {
                playerLayer.frame = bounds
            }
            if let image = posterView.image {
                posterView.frame = fittedRect(natural: image.size)
            }
        }
        CATransaction.commit()
        if let controlsBar {
            let h: CGFloat = isVideo ? min(36, bounds.height) : bounds.height
            controlsBar.frame = CGRect(x: 0, y: bounds.height - h, width: bounds.width, height: h)
        }
    }

    /// CSS Images 3 §5.5 `object-fit` + `object-position` inside the box.
    private func fittedRect(natural: CGSize) -> CGRect {
        let container = bounds.size
        guard natural.width > 0, natural.height > 0, container.width > 0, container.height > 0 else {
            return bounds
        }
        let fitted: CGSize
        switch objectFit {
        case .fill:
            return bounds
        case .contain:
            let s = min(container.width / natural.width, container.height / natural.height)
            fitted = CGSize(width: natural.width * s, height: natural.height * s)
        case .cover:
            let s = max(container.width / natural.width, container.height / natural.height)
            fitted = CGSize(width: natural.width * s, height: natural.height * s)
        case .scaleDown:
            let s = min(min(container.width / natural.width, container.height / natural.height), 1)
            fitted = CGSize(width: natural.width * s, height: natural.height * s)
        case .none:
            fitted = natural
        }
        let x = objectPosition.resolveX(container: container.width, image: fitted.width)
        let y = objectPosition.resolveY(container: container.height, image: fitted.height)
        return CGRect(x: x, y: y, width: fitted.width, height: fitted.height)
    }
}

// MARK: - Controls

/// Minimal native controls: play/pause, a scrubber and the time, inside the element box.
private final class MediaControlsBar: UIView {

    var onPlayPause: (() -> Void)?
    var onSeek: ((Double) -> Void)?

    private let button = UIButton(type: .system)
    private let slider = UISlider()
    private let timeLabel = UILabel()
    private var lastPaused: Bool?

    init(compact: Bool) {
        super.init(frame: .zero)
        backgroundColor = compact ? UIColor(white: 0.93, alpha: 1) : UIColor.black.withAlphaComponent(0.45)
        let tint: UIColor = compact ? .black : .white
        button.tintColor = tint
        button.addTarget(self, action: #selector(tapPlayPause), for: .touchUpInside)
        slider.minimumTrackTintColor = tint
        slider.maximumTrackTintColor = tint.withAlphaComponent(0.3)
        slider.setThumbImage(Self.thumb(color: tint), for: .normal)
        slider.addTarget(self, action: #selector(slid), for: .valueChanged)
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        timeLabel.textColor = tint
        timeLabel.textAlignment = .right
        timeLabel.text = "0:00"
        addSubview(button)
        addSubview(slider)
        addSubview(timeLabel)
        update(paused: true, current: 0, duration: .nan)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        button.frame = CGRect(x: 4, y: 0, width: 32, height: h)
        let labelW: CGFloat = 42
        timeLabel.frame = CGRect(x: bounds.width - labelW - 6, y: 0, width: labelW, height: h)
        let sx = button.frame.maxX + 4
        slider.frame = CGRect(x: sx, y: 0, width: max(0, timeLabel.frame.minX - sx - 6), height: h)
    }

    func update(paused: Bool, current: Double, duration: Double) {
        if lastPaused != paused {
            lastPaused = paused
            let config = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            button.setImage(UIImage(systemName: paused ? "play.fill" : "pause.fill", withConfiguration: config),
                            for: .normal)
        }
        if duration.isFinite, duration > 0, !slider.isTracking {
            slider.value = Float(max(0, min(1, current / duration)))
        }
        timeLabel.text = Self.format(current)
    }

    /// A tap forwarded by a host whose bar takes no touches (HydraDOM's video overlays), in the bar's coordinates.
    func tap(at p: CGPoint) {
        layoutIfNeeded()
        if p.x <= button.frame.maxX + 2 { onPlayPause?(); return }
        guard slider.frame.width > 0, p.x >= slider.frame.minX - 6, p.x <= slider.frame.maxX + 6 else { return }
        let f = Double(max(0, min(1, (p.x - slider.frame.minX) / slider.frame.width)))
        slider.value = Float(f)
        onSeek?(f)
    }

    @objc private func tapPlayPause() { onPlayPause?() }
    @objc private func slid() { onSeek?(Double(slider.value)) }

    private static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return "\(total / 60):" + String(format: "%02d", total % 60)
    }

    private static func thumb(color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { ctx in
            color.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: 10, height: 10))
        }
    }
}

#endif

// MARK: Save Page Report

extension MediaElementCenter {
    /// Every `<video>`/`<audio>` of `root` (flat tree): attributes, `<source>` children and the
    /// controller's HTML state + the AVPlayer item's status/error. For Save Page Report: tells which
    /// path a site's player took (progressive `src`, `blob:` from a MediaSource, HLS, nothing).
    func reportLines(root: HNode) -> [String] {
        var out: [String] = []
        var stack: [HNode] = [root]
        var visited = 0, found = 0
        while let n = stack.popLast(), visited < 200_000 {
            visited += 1
            if n.nodeType == .element, let tag = n.tagName?.lowercased(), tag == "video" || tag == "audio" {
                found += 1
                if found <= 30 { out.append(contentsOf: reportLines(element: n, tag: tag, index: found)) }
            }
            let kids = n.flatTreeChildren
            for i in stride(from: kids.count - 1, through: 0, by: -1) { stack.append(kids[i]) }
        }
        // Controllers of elements no longer (or never) in the document: feature probes, removed players.
        for c in controllers.values where c.node.map({ !isConnected($0) }) ?? true {
            out.append("detached \(Self.label(c.node)) src=\(c.node?.attributes["src"].map { String($0.prefix(200)) } ?? "-")")
            out.append("  " + c.reportLine)
        }
        out.insert("media elements=\(found) controllers=\(controllers.count) livePlayers=\(live.count) appActive=\(appActive) scriptsReady=\(scriptsReady)", at: 0)
        return out
    }

    private func reportLines(element n: HNode, tag: String, index: Int) -> [String] {
        func clip(_ s: String?) -> String { guard let s else { return "-" }; return s.count > 300 ? String(s.prefix(300)) + "…" : s }
        var lines: [String] = []
        let cls = n.attributes["class"].map { "." + $0.split(separator: " ").prefix(3).joined(separator: ".") } ?? ""
        let flags = ["autoplay", "muted", "loop", "playsinline", "controls", "crossorigin"].filter { n.attributes[$0] != nil }
        lines.append("#\(index) <\(tag)\(n.attributes["id"].map { " id=\($0)" } ?? "")\(cls)> preload=\(n.attributes["preload"] ?? "-") \(flags.joined(separator: " ")) connected=\(isConnected(n))")
        lines.append("  src=\(clip(n.attributes["src"])) poster=\(clip(n.attributes["poster"]))")
        for c in n.children where c.tagName?.lowercased() == "source" {
            lines.append("  <source src=\(clip(c.attributes["src"])) type=\(c.attributes["type"] ?? "-") media=\(c.attributes["media"] ?? "-")>")
        }
        if let c = controllers[n.id] {
            lines.append("  " + c.reportLine)
        } else {
            lines.append("  no controller (never connected / never touched)")
        }
        return lines
    }
}

extension MediaElementController {
    var reportLine: String {
        let src = currentSrc.count > 300 ? String(currentSrc.prefix(300)) + "…" : currentSrc
        var s = "currentSrc=\(src.isEmpty ? "-" : src) scheme=\(URL(string: currentSrc)?.scheme ?? "-")"
        s += " networkState=\(networkState) readyState=\(readyState) error=\(errorCode) paused=\(paused) seeking=\(seeking)"
        s += " duration=\(duration) size=\(Int(videoSize.width))x\(Int(videoSize.height)) time=\(String(format: "%.2f", currentTime))"
        s += " player=\(player != nil) suspended=\(nativeSuspended) local=\(isLocalResource) sourceMode=\(sourceMode)"
        if let item {
            s += " item.status=\(item.status.rawValue)"
            if let e = item.error { s += " item.error=\"\(e.localizedDescription)\"" }
            if let ev = item.errorLog()?.events.last { s += " errorLog=\"\(ev.errorStatusCode) \(ev.errorComment ?? "")\"" }
        }
        return s
    }
}

extension MediaElementController {
    /// `getVideoPlaybackQuality()`: "dropped,total" — dropped frames from the item's access log, total
    /// estimated from the media time at the video track's nominal rate (AVFoundation counts no frames).
    var playbackQuality: String {
        let dropped = item?.accessLog()?.events.reduce(0) { $0 + max(0, $1.numberOfDroppedVideoFrames) } ?? 0
        // Never the synchronous `tracks(withMediaType:)` before the asset has its tracks: on a network asset it blocked
        // main for the whole load (a social site's player asks for this every frame: 480 ms hangs as each new a social
        // site reel started).
        var rate: Float = 0
        if let asset, asset.statusOfValue(forKey: "tracks", error: nil) == .loaded {
            rate = asset.tracks(withMediaType: .video).first?.nominalFrameRate ?? 0
        }
        let t = currentTime
        let total = t.isFinite ? Int((t * Double(rate > 0 ? rate : 30)).rounded()) : 0
        return "\(dropped),\(max(total, dropped))"
    }
}
