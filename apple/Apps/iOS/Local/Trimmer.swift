import AVFoundation
import Foundation

/// Cuts the start and end off a recording: its audio, what was heard in
/// it, its highlights and places, all moved so the part kept starts at
/// zero. Either in place, or as a new recording beside the original.
@MainActor
enum Trimmer {
    enum Failure: LocalizedError {
        case gone, tooShort, audio(String)
        var errorDescription: String? {
            switch self {
            case .gone: String(localized: "That recording isn't in jotto any more.")
            case .tooShort: String(localized: "Keep at least a few seconds.")
            case let .audio(why): String(localized: "Couldn't cut the audio. \(why)")
            }
        }
    }

    /// The shortest part that can be kept, in seconds.
    static let shortest = 3.0

    /// How long the recording runs: to its last part, or its end if later.
    static func length(_ r: LocalRecording) -> Double {
        let parts = r.segments.values.map { $0.offset + $0.duration }.max() ?? 0
        return max(parts, r.endedAt.map { $0.timeIntervalSince(r.startedAt) } ?? 0)
    }

    /// A recording that can be trimmed: finished, made on this iPhone (not
    /// imported from the beta's server), with something heard in it, and
    /// none of it still to come from the watch.
    static func canTrim(_ r: LocalRecording) -> Bool {
        r.isEnded && r.polishedAt != nil && r.imported == nil && length(r) > shortest * 2 && r.isWhole()
    }

    /// One audio file of the result: a part of the original, whole or cut.
    struct Piece: Sendable {
        let source: URL
        let destination: URL
        /// Seconds into the source file.
        let from: Double
        let to: Double
        let whole: Bool
    }

    /// Keeps `start...end` (seconds from the start). `asNew` leaves the
    /// original as it is and adds the kept part as its own recording.
    /// Returns the id of the recording that now holds it.
    @discardableResult
    static func trim(_ id: String, start: Double, end: Double, asNew: Bool) async throws -> String {
        let store = LocalStore.shared
        guard let r = store.recordings[id] else { throw Failure.gone }
        let total = length(r)
        let a = max(0, min(start, total)), b = max(a, min(end, total))
        guard b - a >= shortest else { throw Failure.tooShort }

        let newID = asNew ? UUID().uuidString.lowercased() : id
        let (kept, pieces) = cut(r, from: a, to: b, id: newID)

        // The audio first, into a folder of its own; the recording only
        // changes once all of it is there.
        let staging = AudioFiles.directory.appending(path: ".trim-\(newID)")
        let target = AudioFiles.directory.appending(path: newID)
        do {
            try await Self.write(pieces, into: staging)
            let fm = FileManager.default
            if fm.fileExists(atPath: staging.path) {
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.moveItem(at: staging, to: target)
            } else if !asNew {
                // Its audio was already gone: nothing of the old to keep.
                try? fm.removeItem(at: target)
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            PhoneLog.shared.note("trim_failed", error.localizedDescription)
            throw Failure.audio(error.localizedDescription)
        }

        store.update(newID, startedAt: kept.startedAt) { $0 = kept }
        if asNew {
            // Already sent on wherever the original went; don't send it again.
            HandedOn.markHanded(newID)
        }
        PhoneLog.shared.note("trimmed", "\(id) kept=\(Int(b - a))s of \(Int(total))s new=\(asNew)")
        Inbox.shared.syncHistory()
        Pipeline.shared.run()
        return newID
    }

    /// The recording as it is once cut, and the audio files that go with it.
    static func cut(_ r: LocalRecording, from a: Double, to b: Double, id: String) -> (LocalRecording, [Piece]) {
        var out = LocalRecording(id: id, startedAt: r.time.date(at: a))
        out.endedAt = out.startedAt.addingTimeInterval(b - a)
        let pauses = (r.pauses ?? []).filter { $0.at > a && $0.at < b }.map { RecordedTime.Pause(at: $0.at - a, seconds: $0.seconds) }
        if !pauses.isEmpty {
            out.pauses = pauses
            out.stoppedAt = r.time.date(at: b)
        }

        var pieces: [Piece] = []
        var index = 0
        for s in r.segments.values.sorted(by: { $0.index < $1.index }) {
            let sStart = s.offset, sEnd = s.offset + s.duration
            guard sEnd > a, sStart < b else { continue }
            let head = max(0, a - sStart)
            let tail = max(0, sEnd - b)
            let duration = s.duration - head - tail
            guard duration > 0.05 else { continue }
            let phrases = s.phrases.map { list in
                list.compactMap { p -> Phrase? in
                    let mid = (p.start + p.end) / 2
                    guard mid >= head, mid <= s.duration - tail else { return nil }
                    return Phrase(start: max(0, p.start - head), end: min(duration, p.end - head), text: p.text, speaker: p.speaker)
                }
            }
            out.segments[index] = LocalSegment(
                index: index, offset: max(sStart, a) - a, duration: duration,
                phrases: phrases, failed: s.failed, retried: s.retried
            )
            let source = AudioFiles.url(session: r.id, index: s.index)
            if FileManager.default.fileExists(atPath: source.path) {
                pieces.append(Piece(
                    source: source,
                    destination: AudioFiles.directory.appending(path: ".trim-\(id)").appending(path: String(format: "%03d.m4a", index)),
                    from: head, to: s.duration - tail, whole: head == 0 && tail == 0
                ))
            }
            index += 1
        }
        out.segmentCount = index

        // What was said stays as it was written, paragraph by paragraph;
        // a paragraph cut short is cleaned again, and formatted again.
        let blocks = LocalStore.blocks(out).filter { !$0.backchannel }
        out.clean = Dictionary(blocks.map { ($0.text, r.clean[$0.text] ?? Cleanup.clean($0.text)) }) { first, _ in first }
        let tidy = r.tidy?.filter { key, _ in out.clean[key] != nil }
        out.tidy = tidy
        // One finished without tidying has nothing to do again.
        out.tidiedAt = r.tidy == nil || blocks.allSatisfy { tidy?[$0.text] != nil } ? r.tidiedAt : nil

        out.title = r.title
        out.titleByUser = r.titleByUser
        out.titleFromCalendar = r.titleFromCalendar
        out.titleSuggestions = r.titleSuggestions
        out.summary = r.summary
        out.polishedAt = r.polishedAt ?? .now
        out.describedAt = r.describedAt
        out.describeTries = r.describeTries
        out.recordOnly = r.recordOnly
        out.keepsAudio = r.keepsAudio
        out.locale = r.locale
        out.heardAt = r.heardAt
        // Nothing to tell anyone: it was ready before.
        out.notifiedAt = r.notifiedAt ?? .now
        out.askedToOpenAt = r.askedToOpenAt
        out.onPhone = r.onPhone
        out.trimmedFrom = id == r.id ? r.trimmedFrom : r.startedAt
        if id == r.id { out.trimmedInPlace = true }

        out.marks = r.marks.filter { $0 >= a && $0 <= b }.map { $0 - a }
        let sections = (r.sections ?? []).compactMap { s -> LocalRecording.MarkedSection? in
            let start = max(s.start, a), end = min(s.end, b)
            return end - start >= 1 ? .init(start: start - a, end: end - a) : nil
        }
        out.sections = r.sections == nil && sections.isEmpty ? nil : sections

        if let places = r.places {
            // Where it was at the new start: the last place before it.
            var kept = places.filter { $0.at >= a && $0.at <= b }.map { moved($0, to: $0.at - a) }
            if kept.first.map({ $0.at > 1 }) ?? true, let before = places.last(where: { $0.at < a }) {
                kept.insert(moved(before, to: 0), at: 0)
            }
            out.places = kept
        }
        return (out, pieces)
    }

    private static func moved(_ p: PlaceMark, to at: Double) -> PlaceMark {
        PlaceMark(at: at, latitude: p.latitude, longitude: p.longitude, accuracy: p.accuracy,
                  name: p.name, city: p.city, nameless: p.nameless, naming: p.naming)
    }

    /// Copies whole parts as they are and cuts the two at the edges.
    nonisolated private static func write(_ pieces: [Piece], into folder: URL) async throws {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        guard !pieces.isEmpty else { return }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for piece in pieces {
            if piece.whole {
                try fm.copyItem(at: piece.source, to: piece.destination)
                continue
            }
            let asset = AVURLAsset(url: piece.source)
            guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                throw Failure.audio(String(localized: "This audio can't be cut."))
            }
            export.timeRange = CMTimeRange(
                start: CMTime(seconds: piece.from, preferredTimescale: 600),
                end: CMTime(seconds: piece.to, preferredTimescale: 600)
            )
            try await export.export(to: piece.destination, as: .m4a)
        }
    }
}
