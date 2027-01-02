import ActivityKit
import AppIntents
import Foundation
#if !JOTTO_LIVE_EXTENSION
import UIKit
#endif

/// A recording on the lock screen and in the Dynamic Island (designs 10
/// and 11). Compiled into the app and its widget extension. The app
/// starts it when it is open during a recording (iOS only lets an app in
/// front start one), keeps it current, and ends it when the watch stops.
struct RecordingActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var moments: Int = 0
        var sections: Int = 0
        var sectionOpen = false
        /// The latest line heard, for the expanded island only.
        var lastLine: String?
        /// Kept as audio only (speech to text off): no text is on its way.
        var audioOnly: Bool?
        /// Paused by the user.
        var paused: Bool?
        /// The start moved on by the pauses: a timer from it shows what
        /// has been recorded.
        var countsFrom: Date?
        /// Seconds recorded, while it's paused.
        var length: Double?
        /// The watch couldn't be asked to pause or resume.
        var watchAway: Bool?

        var marks: Int { moments + sections }
    }

    let sessionID: String
    let startedAt: Date
}

/// Mark this moment, from the lock screen or the island. Runs in the app.
struct MarkMomentIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Mark this moment"
    static let isDiscoverable = false

    @Parameter(title: "Recording") var sessionID: String

    init() {}
    init(sessionID: String) { self.sessionID = sessionID }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !JOTTO_LIVE_EXTENSION
        if let r = LocalStore.shared.recordings[sessionID] {
            Pipeline.shared.markNow(sessionID, startedAt: r.startedAt)
        }
        #endif
        return .result()
    }
}

/// Pause, from the lock screen or the island. Runs in the app.
struct PauseRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause recording"
    static let isDiscoverable = false

    @Parameter(title: "Recording") var sessionID: String

    init() {}
    init(sessionID: String) { self.sessionID = sessionID }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !JOTTO_LIVE_EXTENSION
        if PhoneRecorder.shared.sessionID == sessionID {
            PhoneRecorder.shared.pause()
            await LiveActivities.shared.updateNow(sessionID)
        } else if await Inbox.shared.askWatchToPause(sessionID, paused: true) {
            await LiveActivities.shared.updateNow(sessionID)
        } else {
            await LiveActivities.shared.couldNotReachWatch(sessionID)
        }
        #endif
        return .result()
    }
}

/// Resume, from the same places. Starts the microphone out of sight, which
/// iOS allows an `AudioRecordingIntent` with a Live Activity up; where it
/// still says no, jotto comes to the front and resumes there.
struct ResumeRecordingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    static let title: LocalizedStringResource = "Resume recording"
    static let isDiscoverable = false

    @Parameter(title: "Recording") var sessionID: String

    init() {}
    init(sessionID: String) { self.sessionID = sessionID }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !JOTTO_LIVE_EXTENSION
        // jotto may have been started for this.
        PhoneRecorder.shared.restorePaused()
        if PhoneRecorder.shared.sessionID == sessionID {
            if !PhoneRecorder.shared.resume(), systemContext.currentMode.canContinueInForeground {
                try await continueInForeground(alwaysConfirm: false)
                for _ in 0..<20 where UIApplication.shared.applicationState != .active {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                PhoneRecorder.shared.resume()
            }
            await LiveActivities.shared.updateNow(sessionID)
        } else if await Inbox.shared.askWatchToPause(sessionID, paused: false) {
            await LiveActivities.shared.updateNow(sessionID)
        } else {
            await LiveActivities.shared.couldNotReachWatch(sessionID)
        }
        #endif
        return .result()
    }
}

/// Start or end a section, from the lock screen or the island. Runs in the app.
struct ToggleSectionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Start or end a section"
    static let isDiscoverable = false

    @Parameter(title: "Recording") var sessionID: String

    init() {}
    init(sessionID: String) { self.sessionID = sessionID }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !JOTTO_LIVE_EXTENSION
        if let r = LocalStore.shared.recordings[sessionID] {
            Pipeline.shared.toggleSection(sessionID, startedAt: r.startedAt)
        }
        #endif
        return .result()
    }
}
