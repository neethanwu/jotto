import AVFoundation
import Foundation

/// The parts left in the watch's folder that should be on their way.
enum StrandedParts {
    static let directory = URL.documentsDirectory.appending(path: "Segments")

    struct Part {
        let url: URL
        let about: [String: Any]
    }

    /// What the phone needs to know of a part, saved next to its audio.
    static func note(for audio: URL) -> URL {
        audio.deletingPathExtension().appendingPathExtension("json")
    }

    /// Finished parts with no transfer under way. One without a note is
    /// either the part being written now (`recording`'s, left alone) or
    /// from 1.4.0 and before: for those the phone is given the time the
    /// file was begun, and works out where in the recording it goes.
    static func find(in directory: URL, sending: Set<String>, recording: String?) -> [Part] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for note in files where note.pathExtension == "json" {
            // Its audio has gone: nothing left to send.
            let audio = note.deletingPathExtension().appendingPathExtension("m4a")
            if !FileManager.default.fileExists(atPath: audio.path) { try? FileManager.default.removeItem(at: note) }
        }
        return files.filter { $0.pathExtension == "m4a" && !sending.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                if let data = try? Data(contentsOf: note(for: url)),
                   let about = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return Part(url: url, about: about)
                }
                return fromBefore(url, recording: recording).map { Part(url: url, about: $0) }
            }
    }

    private static func fromBefore(_ url: URL, recording: String?) -> [String: Any]? {
        let name = url.deletingPathExtension().lastPathComponent
        guard let dash = name.lastIndex(of: "-"), let index = Int(name[name.index(after: dash)...]) else { return nil }
        let session = String(name[..<dash])
        guard UUID(uuidString: session) != nil, session != recording,
              let began = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate,
              // Cut off as jotto was closed mid-part: it can't be opened.
              let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        return ["session": session, "index": index, "recordedAt": began.timeIntervalSince1970,
                "duration": Double(file.length) / file.processingFormat.sampleRate]
    }
}
