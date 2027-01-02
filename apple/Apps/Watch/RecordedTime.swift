import Foundation
import UserNotifications

/// A recording's own time: seconds recorded since it began, with the pauses
/// left out. Parts, marks, sections and places are all placed by it, so a
/// recording plays, exports and counts as if the pauses never happened.
struct RecordedTime: Codable, Hashable, Sendable {
    struct Pause: Codable, Hashable, Sendable {
        /// Where in the recording it was paused.
        let at: Double
        let seconds: Double
    }

    let startedAt: Date
    private(set) var pauses: [Pause] = []
    /// When the pause going on began.
    private(set) var pausedAt: Date?

    init(startedAt: Date, pauses: [Pause] = [], pausedAt: Date? = nil) {
        self.startedAt = startedAt
        self.pauses = pauses
        self.pausedAt = pausedAt
    }

    var isPaused: Bool { pausedAt != nil }
    /// Seconds spent in pauses that have ended.
    var pausedTotal: Double { pauses.reduce(0) { $0 + $1.seconds } }

    /// Grows with every pause and every resume, so of two accounts of the
    /// same recording the later one is known, whatever order they come in.
    var step: Int { pauses.count * 2 + (isPaused ? 1 : 0) }

    /// When it was last paused or resumed.
    var changedAt: Date {
        pausedAt ?? startedAt.addingTimeInterval((pauses.last?.at ?? 0) + pausedTotal)
    }

    /// How much had been recorded by `date`. Within a pause, where it began.
    func offset(of date: Date = .now) -> Double {
        var left = (pausedAt.map { min($0, date) } ?? date).timeIntervalSince(startedAt)
        for pause in pauses {
            guard left > pause.at else { break }
            left = max(pause.at, left - pause.seconds)
        }
        return max(0, left)
    }

    /// The time of day at a point in the recording.
    func date(at offset: Double) -> Date {
        startedAt.addingTimeInterval(offset + pauses.reduce(0) { $0 + ($1.at <= offset ? $1.seconds : 0) })
    }

    mutating func pause(at date: Date = .now) {
        guard pausedAt == nil else { return }
        pausedAt = max(date, startedAt)
    }

    mutating func resume(at date: Date = .now) {
        guard let began = pausedAt else { return }
        let at = offset(of: began)
        pausedAt = nil
        pauses.append(Pause(at: at, seconds: max(0, date.timeIntervalSince(began))))
    }

    // MARK: Between the watch and the iPhone

    var message: [String: Any] {
        var out: [String: Any] = ["pauses": pauses.map { [$0.at, $0.seconds] }]
        if let pausedAt { out["pausedAt"] = pausedAt.timeIntervalSince1970 }
        return out
    }

    /// Nil from a watch whose jotto can't pause.
    init?(_ message: [String: Any], startedAt: Date) {
        guard let pairs = message["pauses"] as? [[Double]] else { return nil }
        self.init(startedAt: startedAt,
                  pauses: pairs.compactMap { $0.count == 2 ? Pause(at: $0[0], seconds: $0[1]) : nil },
                  pausedAt: (message["pausedAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
    }
}

/// The same, for the audio thread, which closes parts by it.
final class RecordedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: RecordedTime

    init(_ time: RecordedTime) { self.time = time }

    func set(_ new: RecordedTime) {
        lock.lock()
        time = new
        lock.unlock()
    }

    func offset(of date: Date) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return time.offset(of: date)
    }
}

/// A paused recording, kept so it can carry on after the system has closed
/// jotto: with the microphone off, nothing keeps it running.
struct PausedRecording: Codable {
    let session: UUID
    let time: RecordedTime
    /// Parts made so far: the next one is numbered from here.
    let parts: Int
    var marks = 0

    private static let key = "pausedRecording"

    static func load() -> PausedRecording? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// Says a recording is still paused, in case that was forgotten. Handed to
/// the system as the pause begins: jotto may not be running by then.
enum StillPaused {
    static let after: TimeInterval = 10 * 60
    private static let id = "still-paused"

    static func schedule(session: String) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Still paused")
        content.body = String(localized: "Nothing recorded for 10 min. Tap to open jotto")
        content.sound = .default
        content.userInfo = ["session": session]
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: after, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    static func cancel() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }
}
