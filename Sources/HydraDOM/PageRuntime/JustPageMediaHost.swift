import CoreGraphics
import Foundation
import Just
import Synchronization

/// Just owns the DOM state on its page thread. The renderer owns AVFoundation on main.
nonisolated final class JustPageMediaHost: JustMediaHost, MediaPlaybackTransport, @unchecked Sendable {
    private struct Resource: Sendable {
        var version: UInt64 = 0
        var time: Double?
    }

    private struct State: Sendable {
        var live = true
        var resources: [UUID: Resource] = [:]
    }

    private weak var page: JustPageHost?
    private let port: JustTaskPort
    private let state = Mutex(State())
    private let mayPlayAudibly: () -> Bool
    private var nativeGesture = false

    init(page: JustPageHost, port: JustTaskPort, mayPlayAudibly: @escaping () -> Bool) {
        self.page = page
        self.port = port
        self.mayPlayAudibly = mayPlayAudibly
    }

    func close() {
        state.withLock { $0.live = false; $0.resources.removeAll() }
        HostHop.toMain { [self] in MediaElementCenter.shared.removePlaybackTransport(self) }
    }

    private func version(for id: UUID, replacing: Bool) -> UInt64? {
        state.withLock {
            guard $0.live else { return nil }
            var resource = $0.resources[id] ?? Resource()
            if replacing { resource.version &+= 1; resource.time = nil }
            $0.resources[id] = resource
            return resource.version
        }
    }

    private func isCurrent(_ id: UUID, _ version: UInt64) -> Bool {
        state.withLock { $0.live && ($0.resources[id]?.version ?? 0) == version }
    }

    private func usePlayer(_ media: JustMediaElement, replacing: Bool = false,
                           _ operation: @escaping @MainActor @Sendable (MediaElementController, UInt64) -> Void) {
        guard let node = hnode(host: media.node), let version = version(for: node.id, replacing: replacing) else { return }
        let weakNode = HWeakRef(wrappedValue: node)
        HostHop.toMain { [weak self] in
            guard let self, let node = weakNode.wrappedValue, self.isCurrent(node.id, version),
                  let controller = MediaElementCenter.shared.controller(for: node, transport: self)
            else { return }
            operation(controller, version)
        }
    }

    private func useMedia(_ node: HNode, version: UInt64? = nil,
                          _ operation: @escaping (JustMediaElement) -> Void) {
        let weakNode = HWeakRef(wrappedValue: node)
        guard port.post({ [weak self] _ in
            guard let self, let node = weakNode.wrappedValue, self.state.withLock({ $0.live }),
                  version.map({ self.isCurrent(node.id, $0) }) ?? true,
                  case let host = node.host,
                  let media = self.page?.mediaContext(for: node)?.mediaElement(for: host)
            else {
                if Self.debug { print("[JustMedia] no media element for \(node.id.uuidString.prefix(6)) (context=\(self?.page?.context != nil))") }
                return
            }
            // Just's live tree: `node.host` is a transient object and the media element holds it weakly (its record
            // pins it only once a task is queued). Keep it alive through the operation, or `noteConnected` finds no
            // node and resource selection never starts (no media loaded on a browser app).
            // `HYDRADOM_JUST_MEDIA_HOST_PIN_LEGACY=1`: old.
            if Self.hostPinLegacy { operation(media) } else { withExtendedLifetime(host) { operation(media) } }
        }) else { return }
        page?.wakeSoon()
    }

    /// `<video>` / `<audio>` sources obey the page's network policy as images do (HydraPageImages.refusedByPolicy):
    /// under `HydraNetworkPolicy.none` an http(s) source reaches no server and the element takes the source failure
    /// path (`error`, MEDIA_ERR_SRC_NOT_SUPPORTED, as WebKit for a blocked load). data: / blob: / file: are not network.
    /// `HYDRADOM_JUST_MEDIA_POLICY_LEGACY=1` = media ignores the policy. `HYDRADOM_JUST_MEDIA_POLICY_DEBUG=1` logs refusals.
    static let policyLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_MEDIA_POLICY_LEGACY"] == "1"
    static let policyDebug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_MEDIA_POLICY_DEBUG"] == "1"
    static func refusedByPolicy(_ url: URL, page: JustPageHost) -> Bool {
        guard !policyLegacy, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let allows = page.config.effectiveNetworkPolicy, !allows(url) else { return false }
        if policyDebug { print("[JustMedia] network policy refused media source \(url.host ?? "?")") }
        return true
    }

    func mediaLoadMetadata(_ media: JustMediaElement, url rawURL: String) {
        if Self.debug { print("[JustMedia] load metadata \(rawURL.prefix(160))") }
        guard let node = hnode(host: media.node) else { return }
        guard let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(),
              let page, ["http", "https", "data", "file"].contains(scheme)
                || (scheme == "blob" && !Self.blobLegacy && page.blobURLs.resolve(url) != nil),   // a Blob's bytes (MediaElementView.playableURL)
              !url.isFileURL || page.config.url.isFileURL,
              !Self.refusedByPolicy(url, page: page)
        else {
            if let version = version(for: node.id, replacing: true) {
                useMedia(node, version: version) { $0.hostFetchFailed() }
            }
            return
        }
        let snapshot = presentation(of: media)
        usePlayer(media, replacing: true) { controller, version in
            controller.loadTransportResource(url, resource: version)
            controller.updateTransportPresentation(snapshot)
        }
    }

    func mediaStartPlayer(_ media: JustMediaElement) {
        usePlayer(media) { controller, _ in controller.startTransportPlayer() }
    }

    func mediaReleasePlayer(_ media: JustMediaElement) {
        usePlayer(media, replacing: true) { controller, version in controller.releaseTransportResource(version) }
    }

    func mediaApplyRate(_ media: JustMediaElement, rate: Double) {
        usePlayer(media) { controller, _ in controller.updateTransportRate(rate) }
    }

    func mediaSeek(_ media: JustMediaElement, to time: Double) {
        usePlayer(media) { controller, _ in controller.seekTransportPlayer(to: time) }
    }

    func mediaMayPlayAudible(_ media: JustMediaElement) -> Bool { nativeGesture || mayPlayAudibly() }

    func mediaCurrentTime(_ media: JustMediaElement) -> Double? {
        guard let node = hnode(host: media.node) else { return nil }
        return state.withLock { $0.resources[node.id]?.time }
    }

    func mediaPresentationChanged(_ media: JustMediaElement) {
        let snapshot = presentation(of: media)
        usePlayer(media) { controller, _ in controller.updateTransportPresentation(snapshot) }
    }

    private func presentation(of media: JustMediaElement) -> MediaPlaybackPresentation {
        MediaPlaybackPresentation(currentSrc: media.currentSrc, networkState: media.networkState,
                                  readyState: media.readyState, duration: media.duration,
                                  videoSize: CGSize(width: media.videoWidth, height: media.videoHeight),
                                  paused: media.paused, seeking: media.seeking, ended: media.ended,
                                  muted: media.muted, volume: media.volume, playbackRate: media.playbackRate,
                                  errorCode: media.errorCode)
    }

    /// `HYDRADOM_JUST_MEDIA_DEBUG=1`: a line per connected element and per metadata load.
    static let debug = ProcessInfo.processInfo.environment["HYDRADOM_JUST_MEDIA_DEBUG"] == "1"
    /// `HYDRADOM_BLOB_MEDIA_LEGACY=1`: a `blob:` media URL fails at once (old), even for a Blob in the store.
    static let blobLegacy = ProcessInfo.processInfo.environment["HYDRADOM_BLOB_MEDIA_LEGACY"] == "1"
    static let hostPinLegacy = ProcessInfo.processInfo.environment["HYDRADOM_JUST_MEDIA_HOST_PIN_LEGACY"] == "1"

    @MainActor func connected(_ node: HNode) {
        if Self.debug { print("[JustMedia] connected \(node.id.uuidString.prefix(6))") }
        useMedia(node) { media in
            if Self.debug {
                print("[JustMedia] noteConnected currentSrc=\(media.currentSrc) networkState=\(media.networkState) srcAttr=\(node.attributes["src"] ?? "nil") hostNil=\(media.node == nil)")
            }
            media.noteConnected()
            if Self.debug { print("[JustMedia] after noteConnected networkState=\(media.networkState)") }
        }
    }
    @MainActor func disconnected(_ node: HNode) { useMedia(node) { $0.noteDisconnected() } }

    @MainActor func togglePlayback(_ node: HNode) {
        useMedia(node) { [weak self] media in
            guard let self else { return }
            if media.paused {
                self.nativeGesture = true
                defer { self.nativeGesture = false }
                _ = media.play()
            } else {
                media.pause()
            }
        }
    }

    @MainActor func seek(_ node: HNode, to time: Double) { useMedia(node) { $0.setCurrentTime(time) } }

    @MainActor func receive(_ update: MediaPlaybackUpdate, from node: HNode, resource: UInt64) {
        guard isCurrent(node.id, resource) else { return }
        useMedia(node, version: resource) { [weak self] media in
            switch update {
            case .metadata(let duration, let size, let audio):
                media.hostMetadata(duration: duration, videoWidth: size.width, videoHeight: size.height, hasAudio: audio)
            case .failure(let code):
                if code == 4 { media.hostFetchFailed() } else { media.hostPlaybackFailed(code: code) }
            case .ready(let enough): media.hostReadiness(enough: enough)
            case .resized(let size): media.hostResize(width: size.width, height: size.height)
            case .waiting: media.hostWaiting()
            case .stalled: media.hostStalled()
            case .time(let time, let buffered, let seekable):
                self?.rememberTime(time, for: node.id)
                media.hostBuffered = buffered.map { JustTimeRange($0.lowerBound, $0.upperBound) }
                media.hostSeekable = seekable.isEmpty ? nil : seekable.map { JustTimeRange($0.lowerBound, $0.upperBound) }
                media.hostTimeUpdate(time)
            case .seeked(let time):
                self?.rememberTime(time, for: node.id)
                media.hostSeeked()
            case .ended: media.hostEnded()
            }
        }
    }

    private func rememberTime(_ time: Double, for id: UUID) {
        guard time.isFinite else { return }
        state.withLock { $0.resources[id]?.time = time }
    }
}
