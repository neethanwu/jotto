import AVFoundation
import Observation
import UserNotifications
import WatchKit
import WidgetKit

/// Background audio capture into rolling segments, with logging for
/// battery drain, interruptions and recovery (the Spike 0 log).
@MainActor @Observable
final class Recorder {
    /// One recorder per app, so App Intents (controls, Action Button) can reach it.
    static let shared = Recorder()

    enum State: String {
        case idle, recording, paused, interrupted
    }

    private(set) var state: State = .idle
    /// Its own time, pauses left out; nil when idle.
    private(set) var time: RecordedTime? {
        didSet { if let time { clock?.set(time) } }
    }
    /// The same for the writer; each recording has its own.
    @ObservationIgnored private var clock: RecordedClock?
    var startedAt: Date? { time?.startedAt }
    private var sessionID: UUID?

    /// Seconds recorded, pauses left out.
    func elapsed(at now: Date = .now) -> TimeInterval { time?.offset(of: now) ?? 0 }
    private(set) var segmentsWritten = 0
    private(set) var lastEvent = "—"
    /// Recent input levels, 0…1, newest last, for the level bars.
    private(set) var levels: [Float] = Array(repeating: 0, count: Recorder.levelCount)
    /// The recording that just ended, shown on the Saved screen.
    private(set) var justSaved: (length: TimeInterval, sentNow: Bool)?
    /// Highlights in this recording, moments and sections, made here or
    /// on the phone; and when the last moment was, for feedback.
    private(set) var marks = 0
    private(set) var lastMarkAt: Date?
    /// When the section being marked began, while one is open.
    private(set) var sectionStartedAt: Date?
    private var sectionLimitTask: Task<Void, Never>?
    /// A forgotten section ends by itself.
    static let sectionLimit: TimeInterval = 600

    static let levelCount = 30
    /// Shorter than this is taken for a mistake (as on the phone, `Pipeline.shortest`).
    static let shortest: TimeInterval = 3
    private let meter = LevelMeter()
    private var meterTask: Task<Void, Never>?
    /// The phone's Live screen is open on this recording and wants the
    /// levels, until then (it asks again every few seconds).
    @ObservationIgnored private var phoneWantsLevelsUntil: Date?
    @ObservationIgnored private var levelsForPhone: [Float] = []

    private let engine = AVAudioEngine()
    private var writer: SegmentWriter?
    private var observers: [NSObjectProtocol] = []
    private var batteryTask: Task<Void, Never>?
    private let log = SpikeLog.shared

    private var battery: Float { WKInterfaceDevice.current().batteryLevel }

    private init() {
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        observeSession()
        restorePaused()
        updateFace()
    }

    // MARK: - Control

    /// Which recording is going, for the phone that asked to start one.
    var sessionInfo: [String: Any] {
        guard state != .idle, let sessionID, let startedAt else { return ["ok": false] }
        return ["ok": true, "session": sessionID.uuidString.lowercased(), "sessionStartedAt": startedAt.timeIntervalSince1970]
    }

    /// The file name parts of the recording going on begin with.
    var currentSession: String? { sessionID?.uuidString.lowercased() }

    func toggle() {
        state == .idle ? start() : stop()
    }

    /// What the Action Button and the control do: start when idle, mark when
    /// recording, carry on when paused.
    func primaryAction(source: String) {
        note("primary_action", "source=\(source) state=\(state.rawValue) app=\(WKApplication.shared().applicationState.rawValue)")
        switch state {
        case .idle: start()
        case .paused: resume()
        case .recording, .interrupted: mark(source: source)
        }
    }

    /// Marks this moment as a highlight without pausing the recording.
    func mark(source: String = "screen") {
        guard state != .idle, state != .paused, let sessionID, let startedAt else { return }
        let offset = elapsed()
        marks += 1
        lastMarkAt = .now
        WKInterfaceDevice.current().play(.click)
        WatchTransfer.shared.sendMark(session: sessionID, startedAt: startedAt, offset: offset)
        note("mark", "offset=\(Int(offset))s source=\(source)")
    }

    /// The [ ] button: the first press opens a section, the second ends it.
    func toggleSection() {
        if sectionStartedAt == nil { beginSection() } else { endSection(reason: "button") }
    }

    private func beginSection() {
        guard state != .idle, state != .paused, sessionID != nil else { return }
        sectionStartedAt = .now
        WKInterfaceDevice.current().play(.directionUp)
        note("section_begin")
        sectionLimitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.sectionLimit))
            guard !Task.isCancelled else { return }
            self?.endSection(reason: "limit")
        }
    }

    private func endSection(reason: String) {
        sectionLimitTask?.cancel()
        sectionLimitTask = nil
        guard let begin = sectionStartedAt, let sessionID, let time else { return }
        sectionStartedAt = nil
        // Stopping and pausing have their own.
        if reason != "stop", reason != "pause" { WKInterfaceDevice.current().play(.directionDown) }
        let start = time.offset(of: begin)
        let end = time.offset()
        marks += 1
        WatchTransfer.shared.sendSection(session: sessionID, startedAt: time.startedAt, start: start, end: end)
        note("section_end", "start=\(Int(start))s end=\(Int(end))s reason=\(reason)")
    }

    func start() {
        guard state == .idle else { return }
        do {
            try activateSession()
        } catch {
            note("session_error", error.localizedDescription)
            return
        }

        let sessionID = UUID()
        let startedAt = Date.now
        prepare(sessionID, time: RecordedTime(startedAt: startedAt))
        guard startEngine() else {
            writer = nil
            time = nil
            self.sessionID = nil
            return
        }
        state = .recording
        segmentsWritten = 0
        marks = 0
        lastMarkAt = nil
        sectionStartedAt = nil
        justSaved = nil
        // Needed for the "tap to keep recording" notice after a call.
        // (Skipped for simulator screenshots, where the prompt would cover the screen.)
        if ProcessInfo.processInfo.environment["JOTTO_AUTOSTART"] == nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        WatchTransfer.shared.sendStart(session: sessionID, startedAt: startedAt)
        updateFace()
        WKInterfaceDevice.current().play(.start)
        note("start", sessionID.uuidString)
        startBatteryLogging()
        startMetering()
    }

    private func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        // Off, as it is by default, the watch doesn't tap for anything
        // while jotto records: a day's messages went by unnoticed.
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
    }

    /// The recording's id, its time, and a writer numbering parts from `parts`.
    private func prepare(_ id: UUID, time: RecordedTime, parts: Int = 0) {
        let clock = RecordedClock(time)
        self.clock = clock
        self.time = time
        sessionID = id
        writer = SegmentWriter(
            directory: StrandedParts.directory,
            sessionID: id,
            from: parts,
            onSegmentClosed: { [weak self] segment in
                // Captures the recording's own values: the recorder may
                // already have stopped by the time the last part closes.
                let offset = clock.offset(of: segment.startedAt)
                Task { @MainActor in
                    self?.segmentsWritten += 1
                    WatchTransfer.shared.sendSegment(segment, session: id, sessionStartedAt: time.startedAt, offset: offset)
                }
            },
            onError: { message in
                SpikeLog.shared.log("writer_error", message)
            }
        )
    }

    // MARK: - Pausing

    /// A tap on the dot. Taken from jotto by a call, it asks for the
    /// microphone back instead.
    func togglePause() {
        switch state {
        case .idle: break
        case .recording: pause()
        case .paused: resume()
        case .interrupted: resumeIfInterrupted()
        }
    }

    func pause() {
        guard state == .recording || state == .interrupted, let sessionID else { return }
        // What was being said belongs to it; nothing after the pause does.
        endSection(reason: "pause")
        stopEngine()
        // Closes the part, so the pause never hides inside one file.
        let parts = writer?.finish() ?? 0
        time?.pause()
        state = .paused
        meterTask?.cancel()
        levels = Array(repeating: 0, count: Self.levelCount)
        levelsForPhone = []
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if let time {
            PausedRecording(session: sessionID, time: time, parts: parts, marks: marks).save()
            WatchTransfer.shared.sendPause(session: sessionID, time: time)
        }
        StillPaused.schedule(session: sessionID.uuidString.lowercased())
        WKInterfaceDevice.current().play(.directionDown)
        updateFace()
        note("pause")
        // The system may put jotto away now the microphone is off.
        WatchTransfer.shared.holdUntilSent()
    }

    func resume() {
        guard state == .paused, let sessionID else { return }
        do {
            try activateSession()
        } catch {
            note("resume_error", error.localizedDescription)
            WKInterfaceDevice.current().play(.failure)
            return
        }
        guard startEngine() else {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            WKInterfaceDevice.current().play(.failure)
            return
        }
        time?.resume()
        state = .recording
        PausedRecording.clear()
        StillPaused.cancel()
        startMetering()
        if batteryTask == nil { startBatteryLogging() }
        if let time { WatchTransfer.shared.sendPause(session: sessionID, time: time) }
        WKInterfaceDevice.current().play(.start)
        updateFace()
        note("resume")
    }

    /// How the recording going on stands, again; the phone skips it if it knows.
    func tellPauses() {
        guard let sessionID, let time, time.step > 0 else { return }
        WatchTransfer.shared.sendPause(session: sessionID, time: time)
    }

    /// The system closed jotto while a recording was paused: it is paused
    /// still, and carries on from where it was.
    private func restorePaused() {
        guard let saved = PausedRecording.load() else { return }
        prepare(saved.session, time: saved.time, parts: saved.parts)
        marks = saved.marks
        state = .paused
        note("paused_restored", saved.session.uuidString)
    }

    /// The dot on the phone's Live screen, or its lock screen. Says how it
    /// stands afterwards, so the phone shows what the watch is doing and
    /// not what it was asked to. Only for the recording still going.
    func pauseFromPhone(session: String, paused: Bool) -> [String: Any] {
        guard state != .idle, currentSession == session.lowercased() else { return ["ok": false] }
        note(paused ? "phone_pause" : "phone_resume")
        if paused { pause() } else { resume() }
        guard let time else { return ["ok": false] }
        return time.message.merging(["ok": (state == .paused) == paused]) { $1 }
    }

    func stop() {
        guard state != .idle else { return }
        PausedRecording.clear()
        StillPaused.cancel()
        endSection(reason: "stop")
        stopEngine()
        let segmentCount = writer?.finish() ?? 0
        writer = nil
        if let sessionID, var ended = time {
            let endedAt = Date.now
            // Stopped while paused: that pause ends here too.
            ended.resume(at: endedAt)
            WatchTransfer.shared.sendFinish(session: sessionID, time: ended, endedAt: endedAt, segmentCount: segmentCount)
            let length = ended.offset(of: endedAt)
            // A few seconds is a tap by mistake: the phone drops it, and it
            // isn't counted or shown as saved here.
            if length >= Self.shortest {
                History.shared.add(startedAt: ended.startedAt, length: length, endedAt: endedAt)
                justSaved = (length, WatchTransfer.shared.isPhoneReachable)
            }
        }
        WKInterfaceDevice.current().play(.stop)
        meterTask?.cancel()
        levels = Array(repeating: 0, count: Self.levelCount)
        phoneWantsLevelsUntil = nil
        levelsForPhone = []
        sessionID = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        batteryTask?.cancel()
        batteryTask = nil
        state = .idle
        time = nil
        updateFace()
        note("stop")

        if let snapshot = log.snapshot() {
            WatchTransfer.shared.send(snapshot, kind: "log")
        }
        WatchTransfer.shared.holdUntilSent()
    }

    /// Held the dot on the phone's Live screen. Only for the recording
    /// still going, so a late message can't stop a new one.
    func stopFromPhone(session: String) {
        guard state != .idle, sessionID?.uuidString.lowercased() == session.lowercased() else {
            note("phone_stop_ignored", session)
            return
        }
        note("phone_stop")
        stop()
    }

    /// Marked on the phone's Live screen: counts here too, and a moment
    /// flashes the star as if pressed.
    func markedOnPhone(session: String, section: Bool) {
        guard state != .idle, sessionID?.uuidString.lowercased() == session.lowercased() else { return }
        marks += 1
        if !section {
            lastMarkAt = .now
            WKInterfaceDevice.current().play(.click)
        }
        note("phone_mark", section ? "section" : "moment")
    }

    #if DEBUG
    static let fakeLevels = ProcessInfo.processInfo.environment["JOTTO_FAKE_LEVELS"] != nil

    /// Simulator screenshots: the recording as if it began `seconds` ago.
    func backdate(_ seconds: TimeInterval) {
        time = startedAt.map { RecordedTime(startedAt: $0.addingTimeInterval(-seconds)) }
    }
    #endif

    /// The phone's Live screen is showing this recording: send it the
    /// levels for a while, so its strip moves with the voice here.
    func phoneWantsLevels(session: String) {
        guard state != .idle, sessionID?.uuidString.lowercased() == session.lowercased() else { return }
        phoneWantsLevelsUntil = .now.addingTimeInterval(12)
    }

    /// Three at a time (three tenths of a second), only while asked.
    private func passToPhone(_ level: Float) {
        guard let until = phoneWantsLevelsUntil, until > .now, let sessionID else {
            levelsForPhone = []
            return
        }
        levelsForPhone.append(level)
        guard levelsForPhone.count >= 3 else { return }
        WatchTransfer.sendLevels(levelsForPhone, session: sessionID.uuidString.lowercased())
        levelsForPhone = []
    }

    /// The watch-face complication: recording or not, and today's line.
    func updateFace() {
        let today = History.shared.today
        WatchFace.save(.init(recordingSince: time.map { $0.startedAt.addingTimeInterval($0.pausedTotal) },
                             pausedLength: state == .paused ? elapsed() : nil,
                             todayCount: today.count, todaySeconds: today.map(\.length).reduce(0, +)))
        WidgetCenter.shared.reloadTimelines(ofKind: WatchFace.kind)
    }

    func dismissSaved() {
        justSaved = nil
    }

    // MARK: - Engine

    /// Samples the meter ten times a second while recording.
    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                var level = self.meter.take()
                #if DEBUG
                // Store screenshots: speech-like bars without anyone speaking (`JOTTO_FAKE_LEVELS=1`).
                if Self.fakeLevels { level = Float.random(in: 0.25...0.95) * (Bool.random() ? 1 : 0.55) }
                #endif
                self.levels.removeFirst()
                self.levels.append(level)
                self.passToPhone(level)
            }
        }
    }

    @discardableResult
    private func startEngine() -> Bool {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let writer else {
            note("engine_error", "no input format")
            return false
        }

        note("engine_format", "\(Int(format.sampleRate)) Hz \(format.channelCount) ch")
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: Self.tap(writer: writer, meter: meter))
        do {
            engine.prepare()
            try engine.start()
            return true
        } catch {
            input.removeTap(onBus: 0)
            note("engine_error", error.localizedDescription)
            return false
        }
    }

    /// Runs on the audio render thread. Built outside the main actor: a
    /// closure written inside a main-actor method inherits that isolation,
    /// and Swift 6 traps when the audio thread calls it.
    nonisolated private static func tap(writer: SegmentWriter, meter: LevelMeter) -> AVAudioNodeTapBlock {
        { buffer, _ in
            writer.append(buffer)
            meter.add(buffer)
        }
    }

    private func stopEngine() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// Restart after an interruption or route/config change. Closes the
    /// current segment so a gap in the audio never hides inside one file.
    @discardableResult
    private func recover(reason: String) -> Bool {
        guard state != .idle, state != .paused else { return false }
        stopEngine()
        writer?.finish()
        let app = WKApplication.shared().applicationState.rawValue
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            state = .interrupted
            note("recover_failed", "\(reason) app=\(app): \(error.localizedDescription)")
            return false
        }
        if startEngine() {
            state = .recording
            note("recovered", "\(reason) app=\(app)")
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.pausedNotice])
            return true
        } else {
            state = .interrupted
            return false
        }
    }

    /// After a call: try a few times (activation can fail for a moment
    /// while the call's audio winds down), then ask for one tap.
    private func resumeAfterInterruption() {
        Task { [weak self] in
            for (attempt, delay) in [0, 1, 3].enumerated() {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard let self, self.state == .interrupted else { return }
                if self.recover(reason: "interruption_ended#\(attempt + 1)") { return }
            }
            self?.notifyPaused()
        }
    }

    /// Coming to the foreground counts as the user's go-ahead to resume.
    func resumeIfInterrupted() {
        guard state == .interrupted else { return }
        recover(reason: "foreground")
    }

    private static let pausedNotice = "paused"

    private func notifyPaused() {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Recording paused")
        content.body = String(localized: "Tap to keep recording.")
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        let request = UNNotificationRequest(identifier: Self.pausedNotice, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        note("paused_notice")
    }

    // MARK: - Observation

    private func observeSession() {
        let center = NotificationCenter.default

        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let info = notification.userInfo ?? [:]
            let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawReason = info[AVAudioSessionInterruptionReasonKey] as? UInt
            let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleInterruption(rawType: rawType, rawReason: rawReason, rawOptions: rawOptions)
            }
        })

        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recover(reason: "config_change") }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recover(reason: "media_services_reset") }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated { self?.note("route_change", "reason=\(reason ?? 0)") }
        })
    }

    private func handleInterruption(rawType: UInt?, rawReason: UInt?, rawOptions: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            guard state == .recording else { return }
            state = .interrupted
            writer?.finish()
            note("interrupt_began", "reason=\(rawReason ?? 0) app=\(WKApplication.shared().applicationState.rawValue)")
        case .ended:
            note("interrupt_ended", "options=\(rawOptions ?? 0) app=\(WKApplication.shared().applicationState.rawValue)")
            guard state == .interrupted else { return }
            // Always try to resume: an always-on recorder should not wait for permission.
            resumeAfterInterruption()
        @unknown default:
            break
        }
    }

    private func startBatteryLogging() {
        batteryTask?.cancel()
        batteryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self, !Task.isCancelled else { return }
                let elapsed = Int(self.elapsed())
                let appState = WKApplication.shared().applicationState.rawValue
                self.log.log("tick", battery: self.battery, "elapsed=\(elapsed)s segments=\(self.segmentsWritten) state=\(self.state.rawValue) app=\(appState) \(WatchTransfer.shared.linkNote)")
                WatchTransfer.shared.wakeIfWanted()
                WatchTransfer.shared.sendStranded()
            }
        }
    }

    func lifecycle(_ phase: String) {
        log.log("lifecycle", battery: battery, phase)
    }

    private func note(_ event: String, _ detail: String = "") {
        lastEvent = event
        log.log(event, battery: battery, detail)
    }
}

/// Recordings for the "4 today · 3 h 18" line: the phone's list (so ones
/// deleted there go), plus ones made here that the phone may not have yet.
@MainActor @Observable
final class History {
    static let shared = History()
    private let key = "history"
    private let phoneKey = "historyFromPhone"

    struct Item: Codable {
        let startedAt: Date
        let length: TimeInterval
        /// Later than start and length say, when it was paused.
        var endedAt: Date?

        var end: Date { endedAt ?? startedAt.addingTimeInterval(length) }
    }

    private struct FromPhone: Codable {
        var items: [Item]
        var at: Date
    }

    /// Made on this watch, the last week.
    private var items: [Item]
    private var phone: FromPhone?

    private init() {
        let defaults = UserDefaults.standard
        items = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
        phone = defaults.data(forKey: phoneKey).flatMap { try? JSONDecoder().decode(FromPhone.self, from: $0) }
    }

    func add(startedAt: Date, length: TimeInterval, endedAt: Date) {
        let weekAgo = Date.now.addingTimeInterval(-7 * 86400)
        items = items.filter { $0.startedAt > weekAgo } + [Item(startedAt: startedAt, length: length, endedAt: endedAt)]
        UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: key)
    }

    /// The phone's list, read from its application context.
    nonisolated static func parse(_ context: [String: Any]) -> (items: [Item], at: Date)? {
        guard let raw = context["history"] as? [[String: Double]], let at = context["at"] as? Double else { return nil }
        let list = raw.compactMap { d -> Item? in
            guard let s = d["startedAt"], let l = d["length"] else { return nil }
            return Item(startedAt: Date(timeIntervalSince1970: s), length: l)
        }
        return (list, Date(timeIntervalSince1970: at))
    }

    func phoneSent(_ sent: (items: [Item], at: Date)?) {
        guard let sent else { return }
        phone = FromPhone(items: sent.items, at: sent.at)
        UserDefaults.standard.set(try? JSONEncoder().encode(phone), forKey: phoneKey)
        Recorder.shared.updateFace()
    }

    var today: [Item] {
        var all = items
        if let phone {
            // Ours that ended before the phone's list and aren't on it were deleted there.
            let known = phone.items.map(\.startedAt.timeIntervalSince1970)
            let ours = items.filter { item in
                !known.contains { abs($0 - item.startedAt.timeIntervalSince1970) < 2 }
                    && item.end > phone.at.addingTimeInterval(-60)
            }
            all = phone.items + ours
        }
        return all.filter { Calendar.current.isDateInToday($0.startedAt) }
    }
}
