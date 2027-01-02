import ActivityKit
import Foundation
import UIKit

/// Keeps the lock-screen and Dynamic Island activity in step with the
/// recording. iOS lets an app start one only while it is in front, so
/// for a watch's recording it starts when jotto is open as the recording
/// begins, or the first time jotto is opened during one; after that it
/// stays until the watch stops. A recording this iPhone makes starts its
/// own first (`begin`), in front or from a shortcut.
@MainActor
final class LiveActivities {
    static let shared = LiveActivities()

    /// A recording this iPhone is about to make: its activity is up
    /// before the recording is in the store, and isn't cleared away as
    /// one without a recording.
    private var starting: String?

    /// The activity for a recording this iPhone is about to make, before
    /// its microphone starts. A shortcut (the Action Button, Siri) starts
    /// jotto in the background, where iOS lets the microphone start only
    /// for a recording it can already show as a Live Activity; an intent
    /// that is a `LiveActivityIntent` may ask for one from there. False
    /// when it couldn't be shown.
    @discardableResult
    func begin(_ id: String, at startedAt: Date) -> Bool {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            PhoneLog.shared.note("live_activity_off", id)
            return false
        }
        do {
            _ = try Activity.request(
                attributes: RecordingActivity(sessionID: id, startedAt: startedAt),
                content: .init(state: .init(), staleDate: nil)
            )
            starting = id
            PhoneLog.shared.note("live_activity_started", "\(id) first")
            return true
        } catch {
            PhoneLog.shared.note("live_activity_failed", "first \(error.localizedDescription)")
            return false
        }
    }

    /// The recording `begin` was for didn't start after all.
    func abandon(_ id: String) {
        if starting == id { starting = nil }
        end(id)
    }

    private var current: Activity<RecordingActivity>? {
        Activity<RecordingActivity>.activities.first { $0.activityState == .active || $0.activityState == .stale }
    }

    /// Start one for the recording going on now, if there is one and
    /// none is showing. Safe to call often.
    func sync() {
        let live = LocalStore.shared.recordings.values.filter { $0.endedAt == nil && $0.imported == nil }
            .max { $0.startedAt < $1.startedAt }
        #if DEBUG
        PhoneLog.shared.note("live_activity_sync", "enabled=\(ActivityAuthorizationInfo().areActivitiesEnabled) live=\(live?.id ?? "-") showing=\(current?.attributes.sessionID ?? "-")")
        #endif
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if live?.id == starting { starting = nil }
        // Activities for recordings that have ended (or were deleted) go.
        let keep = [live?.id, starting].compactMap { $0 }
        Task { await Self.end { !keep.contains($0) } }
        guard let live else { return }
        if current?.attributes.sessionID == live.id {
            update(live.id)
            return
        }
        guard UIApplication.shared.applicationState == .active else { return }
        do {
            _ = try Activity.request(
                attributes: RecordingActivity(sessionID: live.id, startedAt: live.startedAt),
                content: .init(state: state(for: live.id), staleDate: nil)
            )
            PhoneLog.shared.note("live_activity_started", live.id)
        } catch {
            PhoneLog.shared.note("live_activity_failed", error.localizedDescription)
        }
    }

    /// Marks, sections or the latest line changed.
    func update(_ id: String) {
        guard let activity = current, activity.attributes.sessionID == id else { return }
        let state = state(for: id)
        guard state != activity.content.state else { return }
        Task { await Self.push(id, state) }
    }

    /// Pause or Resume didn't get to the watch: the activity says to do it
    /// there, until something changes.
    func couldNotReachWatch(_ id: String) async {
        outOfReach = id
        await Self.push(id, state(for: id))
        Task {
            try? await Task.sleep(for: .seconds(10))
            guard outOfReach == id else { return }
            outOfReach = nil
            update(id)
        }
    }
    private var outOfReach: String?

    /// The state as it is, pushed before returning: an intent's time is up
    /// when it returns.
    func updateNow(_ id: String) async { await Self.push(id, state(for: id)) }

    func end(_ id: String) {
        Task { await Self.end { $0 == id } }
    }

    // Activities aren't Sendable: each async step looks them up itself.
    nonisolated private static func end(where match: @Sendable (String) -> Bool) async {
        for activity in Activity<RecordingActivity>.activities where match(activity.attributes.sessionID) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    nonisolated private static func push(_ id: String, _ state: RecordingActivity.ContentState) async {
        for activity in Activity<RecordingActivity>.activities where activity.attributes.sessionID == id {
            await activity.update(.init(state: state, staleDate: nil))
        }
    }

    private func state(for id: String) -> RecordingActivity.ContentState {
        guard let r = LocalStore.shared.recordings[id] else { return .init(audioOnly: AppConfig.shared.isRecordOnly) }
        let last = LocalStore.transcript(r).last { $0.backchannel != true }
        return .init(
            moments: r.marks.count,
            sections: r.sections?.count ?? 0,
            sectionOpen: Pipeline.shared.openSections[id] != nil,
            lastLine: last.map { String(($0.clean ?? $0.text).suffix(60)) },
            audioOnly: r.isRecordOnly,
            paused: r.isPaused,
            countsFrom: r.startedAt.addingTimeInterval(r.time.pausedTotal),
            length: r.isPaused ? r.elapsed() : nil,
            watchAway: outOfReach == id ? true : nil
        )
    }
}
