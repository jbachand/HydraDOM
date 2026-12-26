// MediaTypeSupport.swift — `canPlayType` (HTML §4.8.11.3): WebKit iOS's answers (WKWebView capture, 2026-09-30), shared
// by the phone's `MediaElementController` and the Apple Watch, which has no playback but answers as the phone does (a
// search site on JeffJS 2026-10-06). Foundation only.
import Foundation

nonisolated enum MediaTypeSupport {
    static func canPlayType(_ raw: String) -> String {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespaces)
        guard !lower.isEmpty else { return "" }
        let parts = lower.split(separator: ";", omittingEmptySubsequences: false)
        let base = parts[0].trimmingCharacters(in: .whitespaces)
        let playable: Set<String> = [
            "video/mp4", "video/x-m4v", "video/quicktime", "video/3gpp", "video/3gpp2", "video/mpeg",
            "video/mp2t", "application/vnd.apple.mpegurl", "application/x-mpegurl",
            "audio/mpegurl", "audio/x-mpegurl", "audio/mpeg", "audio/mp3", "audio/mp4",
            "audio/x-m4a", "audio/aac", "audio/aacp", "audio/x-aac", "audio/wav", "audio/x-wav",
            "audio/wave", "audio/aiff", "audio/x-aiff", "audio/flac", "audio/x-flac", "audio/3gpp",
            // Playback goes through AVPlayer, which has no Ogg demuxer: a page that picks Ogg over MP3/AAC gets a media
            // error — the answer is WebKit's, the decoder is not (yet).
            "audio/ogg",
        ]
        guard playable.contains(base) else { return "" }
        var codecs: String?
        for p in parts.dropFirst() {
            let kv = p.trimmingCharacters(in: .whitespaces)
            if kv.hasPrefix("codecs=") {
                codecs = String(kv.dropFirst("codecs=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            }
        }
        guard let codecs, !codecs.isEmpty else { return "maybe" }
        let known = ["avc1", "avc3", "hvc1", "hev1", "dvh1", "dvhe", "mp4a", "ac-3", "ec-3",
                     "alac", "flac", "mp3", "aac", "1", "opus", "vorbis"]
        // Ogg only with its own audio codecs (WebKit: vorbis / opus "probably").
        if base == "audio/ogg",
           !codecs.split(separator: ",").allSatisfy({ ["vorbis", "opus"].contains($0.trimmingCharacters(in: .whitespaces)) }) {
            return ""
        }
        for codec in codecs.split(separator: ",") {
            let c = codec.trimmingCharacters(in: .whitespaces)
            let family = c.split(separator: ".").first.map(String.init) ?? c
            if !known.contains(family) { return "" }
        }
        return "probably"
    }
}
