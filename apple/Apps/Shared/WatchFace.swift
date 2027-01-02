import Foundation

/// What the watch-face complications show, shared between the watch app
/// (which writes it) and the widget extension (which reads it) through
/// the app group. Without the group the complications still open jotto;
/// they just can't say it's recording.
enum WatchFace {
    static let group = "group.com.neethanwu.jotto"
    static let kind = "com.neethanwu.jotto.face"

    struct State {
        /// Set while a recording is going.
        /// Moved on by its pauses, so a timer from it counts what was recorded.
        var recordingSince: Date?
        /// Seconds recorded, while it's paused.
        var pausedLength: Double?
        var todayCount = 0
        var todaySeconds: Double = 0
    }

    private static var defaults: UserDefaults? { UserDefaults(suiteName: group) }

    static func load() -> State {
        guard let d = defaults else { return State() }
        let since = d.object(forKey: "recordingSince") as? Double
        // Today's numbers are from the day they were written.
        let day = d.object(forKey: "todayDay") as? Double
        let isToday = day.map { Calendar.current.isDateInToday(Date(timeIntervalSince1970: $0)) } ?? false
        return State(
            recordingSince: since.map(Date.init(timeIntervalSince1970:)),
            pausedLength: d.object(forKey: "pausedLength") as? Double,
            todayCount: isToday ? d.integer(forKey: "todayCount") : 0,
            todaySeconds: isToday ? d.double(forKey: "todaySeconds") : 0
        )
    }

    static func save(_ state: State) {
        guard let d = defaults else { return }
        if let since = state.recordingSince {
            d.set(since.timeIntervalSince1970, forKey: "recordingSince")
        } else {
            d.removeObject(forKey: "recordingSince")
        }
        if let paused = state.pausedLength { d.set(paused, forKey: "pausedLength") } else { d.removeObject(forKey: "pausedLength") }
        d.set(state.todayCount, forKey: "todayCount")
        d.set(state.todaySeconds, forKey: "todaySeconds")
        d.set(Date.now.timeIntervalSince1970, forKey: "todayDay")
    }

    /// "38:12", or "1:02:03".
    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// "4 today · 3 h 18", or "Nothing yet today".
    static func todayLine(_ s: State) -> String {
        guard s.todayCount > 0 else { return String(localized: "Nothing yet today") }
        let minutes = Int(s.todaySeconds / 60)
        if minutes < 60 {
            return String(localized: "\(s.todayCount) today · \(minutes) min")
        }
        let remainder = String(format: "%02d", minutes % 60)
        return String(localized: "\(s.todayCount) today · \(minutes / 60) h \(remainder)")
    }
}
