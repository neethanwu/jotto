import Foundation

/// Parts jotto 1.4.0 or before left on the watch, which come with the time
/// they were recorded and not with the recording they belong to. Each waits
/// here until this iPhone knows that recording: the watch lets go of its
/// copy once the part has arrived, and the word of the recording itself can
/// still be on its way.
enum LateParts {
    nonisolated static let directory = URL.documentsDirectory.appending(path: "Late parts")

    struct Held: Equatable {
        let url: URL
        let index: Int
        let recordedAt: Double
        let duration: Double
    }

    /// Moves the file in at once (WatchConnectivity deletes it on return).
    nonisolated static func hold(_ file: URL, session: String, index: Int, recordedAt: Double, duration: Double, in directory: URL = directory) -> Bool {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let place = directory.appending(path: "\(session)_\(index)_\(recordedAt)_\(duration).m4a")
        try? FileManager.default.removeItem(at: place)
        do {
            try FileManager.default.moveItem(at: file, to: place)
            return true
        } catch {
            PhoneLog.shared.later("late_part_move_failed", error.localizedDescription)
            return false
        }
    }

    nonisolated static func held(_ session: String, in directory: URL = directory) -> [Held] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            let f = url.deletingPathExtension().lastPathComponent.split(separator: "_")
            guard f.count == 4, f[0] == session, let index = Int(f[1]), let at = Double(f[2]), let length = Double(f[3]) else { return nil }
            return Held(url: url, index: index, recordedAt: at, duration: length)
        }.sorted { $0.index < $1.index }
    }

    /// Into their recording, by when they were recorded, if it's known.
    @MainActor
    static func place(_ id: String) {
        let fm = FileManager.default
        for part in held(id) {
            guard !LocalStore.shared.isDeleted(id) else {
                try? fm.removeItem(at: part.url)
                continue
            }
            guard let r = LocalStore.shared.recordings[id] else { return }
            let destination = AudioFiles.url(session: id, index: part.index)
            guard r.takes(part.index), !fm.fileExists(atPath: destination.path) else {
                try? fm.removeItem(at: part.url)
                continue
            }
            try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? fm.moveItem(at: part.url, to: destination)) != nil else { continue }
            Library.shared.watchSent(id, startedAt: r.startedAt, index: part.index)
            Pipeline.shared.segmentArrived(id, startedAt: r.startedAt, index: part.index,
                                           offset: r.time.offset(of: Date(timeIntervalSince1970: part.recordedAt)), duration: part.duration)
        }
    }
}
