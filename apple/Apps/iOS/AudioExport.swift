import AVFoundation
import Foundation

/// One m4a of a whole recording, built from its parts: what the Send
/// drawer attaches and what the Get Audio shortcut hands on.
enum AudioExport {
    /// The file, in the temporary directory, named for the recording.
    /// Nil when none of its audio is on this iPhone any more.
    /// `place` is written into it as where it began. `to` puts it there
    /// instead, whatever its name.
    static func file(session id: String, parts: [(index: Int, offset: Double)], named name: String,
                     place: PlaceMark? = nil, to destination: URL? = nil) async -> URL? {
        let out = destination ?? URL.temporaryDirectory.appending(path: "\(safe(name)).m4a")
        var sources: [AudioJoiner.Part] = []
        for part in parts.sorted(by: { $0.index < $1.index }) {
            if let url = try? await API.audio(session: id, index: part.index) { sources.append(.init(url: url, offset: part.offset)) }
        }
        guard !sources.isEmpty else { return nil }
        if await join(sources, place: place, to: out) { return out }
        return await encode(sources, place: place, to: out)
    }

    /// The parts copied across as they are: seconds, however long it is.
    /// Encoding hours of audio again took longer than iOS lets a shortcut
    /// run, and Get Audio timed out.
    private static func join(_ parts: [AudioJoiner.Part], place: PlaceMark?, to out: URL) async -> Bool {
        let joined = place == nil ? out : URL.temporaryDirectory.appending(path: "joined-\(UUID().uuidString).m4a")
        defer { if joined != out { try? FileManager.default.removeItem(at: joined) } }
        do {
            try await Task.detached(priority: .userInitiated) { try AudioJoiner.join(parts, to: joined) }.value
            guard let place else { return true }
            // One whole track now, which can take the place without encoding.
            guard let session = AVAssetExportSession(asset: AVURLAsset(url: joined), presetName: AVAssetExportPresetPassthrough) else { return false }
            session.metadata = [location(place)]
            try? FileManager.default.removeItem(at: out)
            try await session.export(to: out, as: .m4a)
            return true
        } catch {
            PhoneLog.shared.later("audio_join_failed", "\(error)")
            return false
        }
    }

    private static func location(_ place: PlaceMark) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = .quickTimeMetadataLocationISO6709
        item.value = Places.iso6709(place) as NSString
        return item
    }

    /// Encoded afresh, for parts that aren't all alike.
    private static func encode(_ parts: [AudioJoiner.Part], place: PlaceMark?, to out: URL) async -> URL? {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        for part in parts {
            let asset = AVURLAsset(url: part.url)
            guard let source = try? await asset.loadTracks(withMediaType: .audio).first,
                  let length = try? await asset.load(.duration) else { continue }
            try? track.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: source,
                                       at: CMTime(seconds: part.offset, preferredTimescale: 600))
        }
        guard composition.duration.seconds > 0,
              let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else { return nil }
        if let place { session.metadata = [location(place)] }
        try? FileManager.default.removeItem(at: out)
        do {
            try await session.export(to: out, as: .m4a)
            return out
        } catch {
            return nil
        }
    }

    /// A name without the characters file systems trip on.
    static func safe(_ name: String) -> String {
        name.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n")).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
    }
}
