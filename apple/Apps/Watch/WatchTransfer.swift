import Foundation
import Observation
import WatchConnectivity

/// Queues finished segments for transfer to the phone. WatchConnectivity
/// persists the queue across launches and delivers when the phone is reachable.
@MainActor @Observable
final class WatchTransfer: NSObject {
    static let shared = WatchTransfer()

    private(set) var pendingCount = 0
    /// Parts not yet on the phone, grouped by recording, oldest first.
    private(set) var pending: [PendingRecording] = []
    private(set) var isPhoneReachable = false
    /// A nudge that couldn't go (the phone out of reach): sent when it's back.
    @ObservationIgnored private var wakeWanted: String?

    struct PendingRecording: Identifiable {
        let id: String
        let startedAt: Date
        let parts: Int
        let length: TimeInterval
    }

    private override init() {
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Audio segment plus what the phone needs to upload it on its own.
    func sendSegment(_ segment: ClosedSegment, session: UUID, sessionStartedAt: Date, offset: TimeInterval) {
        let about: [String: Any] = [
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": sessionStartedAt.timeIntervalSince1970,
            "index": segment.index,
            "offset": offset,
            // By the clock, which an offset without the pauses can't say.
            "until": segment.endedAt.timeIntervalSince1970,
            "duration": segment.endedAt.timeIntervalSince(segment.startedAt),
        ]
        // Kept beside the audio until it has arrived, so a part whose
        // transfer fails can be sent again (`sendStranded`).
        if let data = try? JSONSerialization.data(withJSONObject: about) {
            try? data.write(to: StrandedParts.note(for: segment.url), options: .atomic)
        }
        send(segment.url, kind: "audio", extra: about)
    }

    /// Parts still on this watch that nothing is sending: their transfer
    /// failed, or the link wasn't up when they closed. WatchConnectivity
    /// drops a failed transfer for good, and the recording had a gap while
    /// its audio sat here. Looked for on activation, on coming to the
    /// front, when the phone is back in reach, and every minute while
    /// recording; never straight after a failure, so a transfer that keeps
    /// failing isn't tried in a loop.
    func sendStranded() {
        let session = WCSession.default
        guard session.activationState == .activated, settled else { return }
        let sending = Set(session.outstandingFileTransfers.map(\.file.fileURL.lastPathComponent))
        let found = StrandedParts.find(in: StrandedParts.directory, sending: sending, recording: Recorder.shared.currentSession)
        guard !found.isEmpty else { return }
        SpikeLog.shared.log("resend", "\(found.count) parts")
        for part in found { send(part.url, kind: "audio", extra: part.about) }
    }

    /// Word of transfers that ended while jotto wasn't running comes just
    /// after activation; until then a part that did arrive looks stranded.
    @ObservationIgnored private var settled = false

    private func settle() {
        Task {
            try? await Task.sleep(for: .seconds(5))
            settled = true
            sendStranded()
        }
    }

    /// Tells the phone a recording started, so it can show it live.
    ///
    /// The nudge goes at once too, carrying the start itself, while jotto
    /// is still in front here: waiting for the queued start to land first
    /// (as the parts' nudges do) took close to a minute once the wrist
    /// went down, by when the phone was out of reach for live messages,
    /// so jotto on the iPhone didn't hear of the recording until the
    /// wrist came up again, half an hour later in a test.
    func sendStart(session: UUID, startedAt: Date) {
        guard WCSession.default.activationState == .activated else { return }
        let start: [String: Any] = [
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": startedAt.timeIntervalSince1970,
        ]
        WCSession.default.transferUserInfo(start.merging(["kind": "start"]) { $1 })
        guard WCSession.default.isReachable else { return }
        Self.sendWake("start, at once", extra: start)
    }

    /// A highlight, as seconds from the start of the recording.
    func sendMark(session: UUID, startedAt: Date, offset: TimeInterval) {
        guard WCSession.default.activationState == .activated else { return }
        WCSession.default.transferUserInfo([
            "kind": "mark",
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": startedAt.timeIntervalSince1970,
            "offset": offset,
        ])
    }

    /// A marked stretch, as seconds from the start of the recording.
    func sendSection(session: UUID, startedAt: Date, start: TimeInterval, end: TimeInterval) {
        guard WCSession.default.activationState == .activated else { return }
        WCSession.default.transferUserInfo([
            "kind": "section",
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": startedAt.timeIntervalSince1970,
            "offset": start,
            "end": end,
        ])
    }

    /// Tells the phone the recording was paused or resumed. Like the start,
    /// it goes at once too while the phone is in reach.
    func sendPause(session: UUID, time: RecordedTime) {
        guard WCSession.default.activationState == .activated else { return }
        let about = time.message.merging([
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": time.startedAt.timeIntervalSince1970,
        ]) { $1 }
        WCSession.default.transferUserInfo(about.merging(["kind": "pause"]) { $1 })
        guard WCSession.default.isReachable else { return }
        Self.sendWake(time.isPaused ? "paused" : "resumed", extra: about)
    }

    /// Tells the phone the recording ended. `transferUserInfo` is queued and
    /// guaranteed like file transfers, and may arrive before the last segment.
    func sendFinish(session: UUID, time: RecordedTime, endedAt: Date, segmentCount: Int) {
        WCSession.default.transferUserInfo(time.message.merging([
            "kind": "finish",
            "session": session.uuidString.lowercased(),
            "sessionStartedAt": time.startedAt.timeIntervalSince1970,
            "endedAt": endedAt.timeIntervalSince1970,
            "segmentCount": segmentCount,
        ]) { $1 })
        SpikeLog.shared.log("finish_sent", "\(session.uuidString) segments=\(segmentCount)")
    }

    func send(_ url: URL, kind: String, extra: [String: Any] = [:]) {
        let session = WCSession.default
        guard session.activationState == .activated else {
            SpikeLog.shared.log("transfer_skipped", "\(kind) session not active")
            return
        }
        var metadata: [String: Any] = ["kind": kind, "name": url.lastPathComponent]
        metadata.merge(extra) { _, new in new }
        session.transferFile(url, metadata: metadata)
        refreshPending()
    }

    /// Parts and messages sent this way don't wake jotto on the iPhone:
    /// iOS hands them over only the next time it runs, which was when it
    /// was opened. A live message does wake it, so every part that lands
    /// there (and the start and the finish) is followed by one, and the
    /// phone transcribes while the recording goes on. Out of reach, the
    /// nudge waits until the phone is back.
    func wakePhone(_ reason: String) {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard session.isReachable else {
            if wakeWanted == nil { SpikeLog.shared.log("wake_unreachable", reason) }
            wakeWanted = reason
            return
        }
        wakeWanted = nil
        Self.sendWake(reason)
    }

    /// A nudge still owed, now the phone is in reach: for when reach came
    /// back without word of it (just after the session started, it said
    /// out of reach and never said otherwise; checked every minute).
    func wakeIfWanted() {
        guard let reason = wakeWanted, WCSession.default.isReachable else { return }
        wakePhone("\(reason), found in reach")
    }

    /// Outside the main actor, so no handler inherits its isolation on
    /// WatchConnectivity's queue.
    nonisolated private static func sendWake(_ reason: String, extra: [String: Any] = [:]) {
        let message = extra.merging(["kind": "wake", "reason": reason]) { $1 }
        WCSession.default.sendMessage(message, replyHandler: { @Sendable _ in
            SpikeLog.shared.log("wake_ok", reason)
        }, errorHandler: { @Sendable error in
            SpikeLog.shared.log("wake_failed", "\(reason) \(error.localizedDescription)")
            Task { @MainActor in
                if WatchTransfer.shared.wakeWanted == nil { WatchTransfer.shared.wakeWanted = reason }
            }
        })
    }

    /// Whether the phone is in reach for live messages, and how much is
    /// waiting to go, for the log.
    var linkNote: String {
        let session = WCSession.default
        return "reach=\(session.isReachable ? 1 : 0) queued=\(session.outstandingFileTransfers.count)"
    }

    /// Once a recording stops, watchOS can put the app away before its
    /// last part has reached the phone, and the nudge with it. Asks for a
    /// little time until nothing is left to send (half a minute at most).
    func holdUntilSent() {
        let done = DispatchSemaphore(value: 0)
        holding = done
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Sending the recording to iPhone") { expired in
            if expired {
                done.signal()
                return
            }
            _ = done.wait(timeout: .now() + 30)
        }
    }

    @ObservationIgnored private var holding: DispatchSemaphore?

    /// Something finished sending: wake the phone for it, and let go of
    /// the time asked for once nothing is left.
    private func sent(_ what: String?, othersLeft: Bool) {
        refreshPending()
        if let what { wakePhone(what) }
        if !othersLeft, let holding {
            self.holding = nil
            holding.signal()
        }
    }

    func refreshPending() {
        let transfers = WCSession.default.outstandingFileTransfers
        pendingCount = transfers.count
        isPhoneReachable = WCSession.default.isReachable
        var groups: [String: (start: Date, parts: Int, length: TimeInterval)] = [:]
        for t in transfers {
            let meta = t.file.metadata ?? [:]
            guard meta["kind"] as? String == "audio",
                  let id = meta["session"] as? String,
                  let started = meta["sessionStartedAt"] as? Double else { continue }
            let g = groups[id] ?? (Date(timeIntervalSince1970: started), 0, 0)
            groups[id] = (g.start, g.parts + 1, g.length + ((meta["duration"] as? Double) ?? 0))
        }
        pending = groups.map { PendingRecording(id: $0.key, startedAt: $0.value.start, parts: $0.value.parts, length: $0.value.length) }
            .sorted { $0.startedAt < $1.startedAt }
    }
}

/// WatchConnectivity's reply handler, carried to the main actor.
private struct Reply: @unchecked Sendable {
    let send: ([String: Any]) -> Void
}

extension WatchTransfer {
    /// This watch's model ("Watch7,5"), so the iPhone's Settings can say
    /// which ways of starting it has: an Action Button, double tap.
    nonisolated static var hardware: String {
        #if targetEnvironment(simulator)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return model }
        #endif
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    nonisolated private static func shareHardware(_ session: WCSession) {
        let model = hardware
        guard session.applicationContext["hardware"] as? String != model else { return }
        try? session.updateApplicationContext(["hardware": model])
    }
}

extension WatchTransfer: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        SpikeLog.shared.log("wc_activated", "state=\(activationState.rawValue) \(error?.localizedDescription ?? "")")
        let sent = History.parse(session.receivedApplicationContext)
        if activationState == .activated { Self.shareHardware(session) }
        Task { @MainActor in
            self.refreshPending()
            History.shared.phoneSent(sent)
            if activationState == .activated {
                self.settle()
                // Resumed as jotto was opened, before this link was up.
                Recorder.shared.tellPauses()
            }
        }
    }

    /// The phone asks: "stop" from its Live screen, or says it marked a
    /// moment or a section there. Live message when the watch app is
    /// reachable (with or without a reply wanted), else queued user info.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        // The phone's record button: start here, and say which recording.
        if message["kind"] as? String == "start" {
            let reply = Reply(send: replyHandler)
            Task { @MainActor in
                // One paused here carries on, as the Action Button does.
                if Recorder.shared.state == .paused { Recorder.shared.resume() } else { Recorder.shared.start() }
                // The microphone wouldn't start: the phone records instead.
                reply.send(Recorder.shared.state == .paused ? ["ok": false] : Recorder.shared.sessionInfo)
            }
            return
        }
        // Paused or resumed from the phone, live only: queued, it could
        // pause a recording long after it was meant to.
        if let kind = message["kind"] as? String, kind == "pause" || kind == "resume", let id = message["session"] as? String {
            let reply = Reply(send: replyHandler)
            Task { @MainActor in reply.send(Recorder.shared.pauseFromPhone(session: id, paused: kind == "pause")) }
            return
        }
        let command = (message["kind"] as? String, message["session"] as? String)
        Task { @MainActor in Self.handle(command) }
        replyHandler(["ok": true])
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let command = (message["kind"] as? String, message["session"] as? String)
        Task { @MainActor in Self.handle(command) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        let command = (userInfo["kind"] as? String, userInfo["session"] as? String)
        Task { @MainActor in Self.handle(command) }
    }

    private static func handle(_ command: (kind: String?, session: String?)) {
        guard let session = command.session else { return }
        switch command.kind {
        case "stop": Recorder.shared.stopFromPhone(session: session)
        case "mark": Recorder.shared.markedOnPhone(session: session, section: false)
        case "section": Recorder.shared.markedOnPhone(session: session, section: true)
        case "levels": Recorder.shared.phoneWantsLevels(session: session)
        default: break
        }
    }

    /// Levels for the phone's Live screen: live only, nothing queued, since
    /// they're stale a moment later. Outside the main actor, so no handler
    /// inherits its isolation on WatchConnectivity's queue.
    nonisolated static func sendLevels(_ levels: [Float], session id: String) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        session.sendMessage(["kind": "levels", "session": id, "levels": levels.map(Double.init)],
                            replyHandler: nil, errorHandler: nil)
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        let sent = History.parse(context)
        Task { @MainActor in History.shared.phoneSent(sent) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.refreshPending()
            if reachable, let reason = self.wakeWanted { self.wakePhone("\(reason), back in reach") }
            if reachable { self.sendStranded() }
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let url = fileTransfer.file.fileURL
        let meta = fileTransfer.file.metadata ?? [:]
        var wake: String?
        if let error {
            SpikeLog.shared.log("transfer_failed", "\(url.lastPathComponent) \(error.localizedDescription)")
        } else {
            // The phone owns the audio now; free watch storage.
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: StrandedParts.note(for: url))
            if meta["kind"] as? String == "audio" { wake = "part \(meta["index"] as? Int ?? -1)" }
        }
        let othersLeft = session.outstandingFileTransfers.contains { $0 !== fileTransfer }
            || !session.outstandingUserInfoTransfers.isEmpty
        Task { @MainActor in self.sent(wake, othersLeft: othersLeft) }
    }

    /// The start and the finish wake the phone too: the start so the
    /// timeline shows the recording going, the finish so the last of it
    /// is put together without waiting to be opened.
    nonisolated func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        let kind = userInfoTransfer.userInfo["kind"] as? String
        if let error { SpikeLog.shared.log("info_failed", "\(kind ?? "?") \(error.localizedDescription)") }
        let wake = error == nil && (kind == "start" || kind == "finish") ? kind : nil
        let othersLeft = !session.outstandingFileTransfers.isEmpty
            || session.outstandingUserInfoTransfers.contains { $0 !== userInfoTransfer }
        Task { @MainActor in self.sent(wake, othersLeft: othersLeft) }
    }
}
