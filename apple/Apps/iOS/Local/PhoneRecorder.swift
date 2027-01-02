import AVFoundation
import Observation
import UIKit
import WatchConnectivity

/// Recording on the iPhone itself, for when the watch isn't on the wrist
/// or its app isn't running. The same parts as the watch (about a minute,
/// cut at a pause), fed into the same pipeline, so the timeline, Live, the
/// lock screen and the transcript don't know the difference.
///
/// A call takes the microphone: the recording pauses (the part so far is
/// closed) and picks up again when the call ends, as one recording with a
/// gap where the call was.
@MainActor @Observable
final class PhoneRecorder {
    static let shared = PhoneRecorder()

    private(set) var sessionID: String?
    /// Its own time, pauses left out.
    private(set) var time: RecordedTime? {
        didSet { if let time { clock?.set(time) } }
    }
    /// The same for the writer; each recording has its own.
    @ObservationIgnored private var clock: RecordedClock?
    var startedAt: Date? { time?.startedAt }
    /// A call or another app has the microphone.
    private(set) var interrupted = false
    var paused: Bool { time?.isPaused == true }
    var isRecording: Bool { sessionID != nil }

    /// Seconds recorded, pauses left out.
    func elapsed(at now: Date = .now) -> TimeInterval { time?.offset(of: now) ?? 0 }

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var writer: SegmentWriter?
    @ObservationIgnored private let meter = LevelMeter()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            MainActor.assumeIsolated { PhoneRecorder.shared.interruption(type) }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PhoneRecorder.shared.restart(reason: "config_change") }
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PhoneRecorder.shared.restartIfInterrupted() }
        })
    }

    enum StartError: LocalizedError {
        case noMicrophone, couldNotStart(String)
        var errorDescription: String? {
            switch self {
            case .noMicrophone: String(localized: "jotto needs the microphone to record. Turn it on in Settings → jotto.")
            case let .couldNotStart(reason): String(localized: "Couldn't start recording. \(reason)")
            }
        }
    }

    /// Starts a recording on this iPhone and returns its id.
    ///
    /// Its Live Activity goes up first, then the microphone. From a
    /// shortcut jotto runs in the background, and there iOS turns down
    /// the microphone ("Session activation failed") unless the recording
    /// already shows as a Live Activity; in front the order makes no
    /// difference. If the microphone doesn't start, the activity comes
    /// down again.
    func start() async throws -> String {
        if let sessionID {
            if paused, !resume() { throw StartError.couldNotStart(String(localized: "The microphone didn't start.")) }
            return sessionID
        }
        guard await AVAudioApplication.requestRecordPermission() else { throw StartError.noMicrophone }
        let uuid = UUID()
        let id = uuid.uuidString.lowercased()
        let startedAt = Date.now
        LiveActivities.shared.begin(id, at: startedAt)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
        } catch {
            LiveActivities.shared.abandon(id)
            PhoneLog.shared.note("phone_start_failed", "\((error as NSError).code) \(error.localizedDescription) state=\(UIApplication.shared.applicationState.rawValue)")
            throw StartError.couldNotStart(error.localizedDescription)
        }

        prepare(uuid, time: RecordedTime(startedAt: startedAt))
        guard startEngine() else {
            writer = nil
            time = nil
            sessionID = nil
            try? AVAudioSession.sharedInstance().setActive(false)
            LiveActivities.shared.abandon(id)
            throw StartError.couldNotStart(String(localized: "The microphone didn't start."))
        }
        interrupted = false
        Library.shared.watchStarted(id, at: startedAt)
        Pipeline.shared.started(id, at: startedAt)
        LocalStore.shared.update(id, startedAt: startedAt) { $0.onPhone = true }
        PhoneLog.shared.note("phone_start", id)
        return id
    }

    /// The recording's id, its time, and a writer numbering parts from `parts`.
    private func prepare(_ uuid: UUID, time: RecordedTime, parts: Int = 0) {
        let id = uuid.uuidString.lowercased()
        let clock = RecordedClock(time)
        self.clock = clock
        self.time = time
        sessionID = id
        writer = SegmentWriter(
            directory: URL.temporaryDirectory.appending(path: "PhoneSegments"),
            sessionID: uuid,
            from: parts,
            onSegmentClosed: Self.closed(id: id, startedAt: time.startedAt, clock: clock),
            onError: { PhoneLog.shared.later("phone_writer_error", $0) }
        )
    }

    // MARK: - Pausing

    func pause() {
        guard let id = sessionID, let uuid = UUID(uuidString: id), !paused else { return }
        stopEngine()
        // Closes the part, so the pause never hides inside one file.
        let parts = writer?.finish() ?? 0
        time?.pause()
        interrupted = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        guard let time else { return }
        PausedRecording(session: uuid, time: time, parts: parts).save()
        StillPaused.schedule(session: id)
        Pipeline.shared.pauseChanged(id, to: time)
        PhoneLog.shared.note("phone_pause", id)
    }

    /// False if the microphone wouldn't start: it stays paused.
    @discardableResult
    func resume() -> Bool {
        guard let id = sessionID, paused else { return sessionID != nil }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
        } catch {
            PhoneLog.shared.note("phone_resume_failed", "user \(error.localizedDescription) state=\(UIApplication.shared.applicationState.rawValue)")
            return false
        }
        guard startEngine() else {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            return false
        }
        time?.resume()
        interrupted = false
        PausedRecording.clear()
        StillPaused.cancel()
        if let time { Pipeline.shared.pauseChanged(id, to: time) }
        PhoneLog.shared.note("phone_resume", id)
        return true
    }

    /// iOS closed jotto while a recording was paused: it is paused still,
    /// and carries on from where it was. Left for half a day, it's over.
    func restorePaused() {
        guard sessionID == nil, let saved = PausedRecording.load() else { return }
        let id = saved.session.uuidString.lowercased()
        guard let r = LocalStore.shared.recordings[id], !r.isEnded else {
            PausedRecording.clear()
            StillPaused.cancel()
            return
        }
        prepare(saved.session, time: saved.time, parts: saved.parts)
        PhoneLog.shared.note("phone_paused_restored", id)
        if Date.now.timeIntervalSince(saved.time.changedAt) > Pipeline.pausedFor { stop() }
    }

    func stop() {
        guard let id = sessionID, var time else { return }
        stopEngine()
        PausedRecording.clear()
        StillPaused.cancel()
        let count = writer?.finish() ?? 0
        writer = nil
        sessionID = nil
        self.time = nil
        interrupted = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let stoppedAt = Date.now
        // Stopped while paused: that pause ends here too.
        time.resume(at: stoppedAt)
        let startedAt = time.startedAt, pauses = time.pauses
        let endedAt = startedAt.addingTimeInterval(time.offset(of: stoppedAt))
        // The last part is moved in on the main actor just after this; the
        // pipeline waits for every part the count says there is.
        Task { @MainActor in
            Library.shared.watchFinished(id, startedAt: startedAt, endedAt: endedAt, segmentCount: count)
            Pipeline.shared.finished(id, startedAt: startedAt, endedAt: endedAt, segmentCount: count,
                                     pauses: pauses, stoppedAt: stoppedAt)
        }
        PhoneLog.shared.note("phone_stop", "\(id) parts=\(count)")
    }

    /// A part is done: into the recording's folder, as if the watch sent it.
    /// Built outside the main actor: the writer calls it on the audio thread.
    nonisolated private static func closed(id: String, startedAt: Date, clock: RecordedClock) -> @Sendable (ClosedSegment) -> Void {
        { segment in
            let destination = AudioFiles.url(session: id, index: segment.index)
            try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.moveItem(at: segment.url, to: destination)
            } catch {
                PhoneLog.shared.later("phone_segment_move_failed", error.localizedDescription)
                return
            }
            let offset = clock.offset(of: segment.startedAt)
            let duration = segment.endedAt.timeIntervalSince(segment.startedAt)
            Task { @MainActor in
                Library.shared.watchSent(id, startedAt: startedAt, index: segment.index)
                Pipeline.shared.segmentArrived(id, startedAt: startedAt, index: segment.index, offset: offset, duration: duration)
            }
        }
    }

    // MARK: - Engine

    private func startEngine() -> Bool {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let writer else { return false }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: Self.tap(writer, meter: meter))
        do {
            engine.prepare()
            try engine.start()
            return true
        } catch {
            input.removeTap(onBus: 0)
            PhoneLog.shared.note("phone_engine_error", error.localizedDescription)
            return false
        }
    }

    nonisolated private static func tap(_ writer: SegmentWriter, meter: LevelMeter) -> AVAudioNodeTapBlock {
        { buffer, _ in
            writer.append(buffer)
            meter.add(buffer)
        }
    }

    /// The loudest the microphone has been since the last call, 0…1, for
    /// the Live screen's level strip.
    func takeLevel() -> Float { meter.take() }

    private func stopEngine() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    // MARK: - Calls and other interruptions

    private func interruption(_ type: AVAudioSession.InterruptionType?) {
        guard isRecording, !paused, let type else { return }
        switch type {
        case .began:
            interrupted = true
            stopEngine()
            // Close the part, so the gap never hides inside one file.
            writer?.finish()
            PhoneLog.shared.note("phone_interrupted")
        case .ended:
            restart(reason: "interruption_ended")
        @unknown default:
            break
        }
    }

    private func restart(reason: String) {
        guard isRecording, !paused else { return }
        stopEngine()
        writer?.finish()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            interrupted = true
            PhoneLog.shared.note("phone_resume_failed", "\(reason) \(error.localizedDescription)")
            return
        }
        interrupted = !startEngine()
        PhoneLog.shared.note(interrupted ? "phone_resume_failed" : "phone_resumed", reason)
    }

    private func restartIfInterrupted() {
        if interrupted, !paused { restart(reason: "foreground") }
    }
}

/// The record button: the watch records if its app is open and in reach
/// (it has the better microphone, on the wrist); otherwise this iPhone does.
enum RecordStarter {
    enum Where { case watch, phone }

    @MainActor
    static func start() async throws -> (id: String, on: Where) {
        // Paused here: recording means carrying on with that one.
        if !PhoneRecorder.shared.paused, let id = await Inbox.shared.askWatchToStart() {
            return (id, .watch)
        }
        return (try await PhoneRecorder.shared.start(), .phone)
    }
}
