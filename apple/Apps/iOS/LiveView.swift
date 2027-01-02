import SwiftUI

/// A recording in progress. Always dark: the timer, the breathing dot,
/// Mark and Section (the same as the watch's star and [ ]), and the latest
/// transcript as it arrives (about a minute behind, since the watch sends
/// audio in parts of about a minute). Hold the dot for a second to stop,
/// as on the watch: the phone asks the watch to stop, or stops itself when
/// the recording is on the phone. A tap on the dot pauses and resumes.
struct LiveView: View {
    let id: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var detail: SessionDetail?
    /// The star turns orange for a moment after a mark, as on the watch.
    @State private var justMarked = false
    @State private var holding = false
    /// When the phone asked the watch to stop, until the recording ends.
    @State private var stopAskedAt: Date?
    /// Pause or resume, asked of the watch and not yet answered; then
    /// whether it couldn't be reached.
    @State private var asking: Bool?
    @State private var askFailed: Bool?
    /// How far the screen has been pulled down to close it.
    @State private var pull: CGFloat = 0
    private var pipeline: Pipeline { .shared }
    private var sectionOpen: Bool { pipeline.openSections[id] != nil }
    private var highlightCount: Int {
        let r = LocalStore.shared.recordings[id]
        return (r?.marks.count ?? 0) + (r?.sections?.count ?? 0)
    }

    private var entry: TimelineEntry? { Library.shared.entries.first { $0.id == id } }
    private var startedAt: Date? { detail?.startedAt ?? entry?.startedAt }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                CircleIconButton(glyph: .down, label: String(localized: "Close"), fill: .ink900, color: .ink50) { dismiss() }
                Spacer()
                // Which one is listening: the record button starts on the
                // watch when jotto is open there, otherwise on this iPhone.
                Label(onPhone ? String(localized: "On this iPhone") : String(localized: "On your watch"), systemImage: onPhone ? "iphone" : "applewatch")
                    .labelStyle(WhereLabelStyle())
                    .font(.scaled(13, .medium, relativeTo: .footnote))
                    .foregroundStyle(Color.ink400)
                    .padding(.leading, 10)
                    .padding(.trailing, 12)
                    .frame(height: 32)
                    .background(Color.ink900, in: Capsule())
            }
            .padding(.horizontal, 16)
            .frame(height: 52)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(Format.clock(elapsed(at: context.date)))
                    .font(.timer)
                    .tracking(-1.44)
                    .foregroundStyle(isPaused ? Color.ink400 : Color.ink50)
                    .contentTransition(.numericText())
            }
            .padding(.top, 40)

            LevelStrip(still: isPaused)
                .padding(.top, 16)

            HoldToStopDot(holding: $holding, paused: isPaused, pulling: pull > 0) { togglePause() } onStop: { stop() }
                // Dimmed until the watch has answered.
                .opacity(asking == nil ? 1 : 0.5)
                .animation(.easeOut(duration: 0.2), value: asking)
                .padding(.top, 24)

            if let startedAt {
                HStack(spacing: 10) {
                    LivePill(label: String(localized: "Mark"), glyph: .star, accent: justMarked) { mark(startedAt) }
                    LivePill(label: sectionOpen ? String(localized: "End section") : String(localized: "Section"), glyph: .brackets, accent: sectionOpen) {
                        pipeline.toggleSection(id, startedAt: startedAt)
                    }
                }
                .opacity(isPaused ? 0.35 : 1)
                .disabled(isPaused)
                .padding(.top, 20)
                .sensoryFeedback(.impact(weight: .medium), trigger: highlightCount)
                .sensoryFeedback(.selection, trigger: sectionOpen)
                .sensoryFeedback(.impact(weight: .medium), trigger: isPaused)

                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(metaLine(startedAt, now: context.date))
                    .font(.scaled(13, .medium, relativeTo: .footnote))
                    .foregroundStyle(isPaused ? Color.ink50 : Color.ink500)
                    .contentTransition(.numericText())
                }
                    .padding(.top, 20)
                    .animation(.easeOut(duration: 0.2), value: highlightCount)
            }

            Spacer(minLength: 24)
            captions
                .padding(.horizontal, 24)
                .padding(.bottom, 48)
        }
        .background {
            // Rounded at the top once it's being pulled, like a card.
            UnevenRoundedRectangle(topLeadingRadius: pull > 0 ? 44 : 0, topTrailingRadius: pull > 0 ? 44 : 0, style: .continuous)
                .fill(Color.ink950)
                .ignoresSafeArea()
                .animation(.easeOut(duration: 0.15), value: pull > 0)
        }
        .offset(y: pull)
        // Pull down anywhere to close, like a sheet; the recording carries on.
        .simultaneousGesture(
            DragGesture(minimumDistance: 16)
                .onChanged { value in
                    let dy = value.translation.height
                    guard dy > 0, dy > abs(value.translation.width), !holding else { return }
                    pull = dy
                }
                .onEnded { value in
                    guard pull > 0 else { return }
                    if pull > 140 || value.predictedEndTranslation.height > 420 {
                        dismiss()
                    } else {
                        withAnimation(.spring(duration: 0.3, bounce: 0.1)) { pull = 0 }
                    }
                }
        )
        .preferredColorScheme(.dark)
        .toolbar(.hidden, for: .navigationBar)
        .task { await poll() }
        .onAppear { LiveLevels.shared.open(id) }
        .onDisappear { LiveLevels.shared.close(id) }
        .onChange(of: entry?.state) { old, state in
            // Finished on the watch: show the transcript instead. Gone
            // altogether: stopped within a few seconds, taken for a mistake.
            if let state, state != .live { dismiss() }
            if old != nil, state == nil { dismiss() }
        }
    }

    private func mark(_ startedAt: Date) {
        pipeline.markNow(id, startedAt: startedAt)
        withAnimation(.easeOut(duration: 0.15)) { justMarked = true }
        Task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeOut(duration: 0.3)) { justMarked = false }
        }
    }

    private var onPhone: Bool { PhoneRecorder.shared.sessionID == id }

    private var isPaused: Bool {
        onPhone ? PhoneRecorder.shared.paused : (LocalStore.shared.recordings[id]?.isPaused == true)
    }

    private func elapsed(at now: Date) -> TimeInterval {
        if onPhone { return PhoneRecorder.shared.elapsed(at: now) }
        return LocalStore.shared.recordings[id]?.elapsed(at: now)
            ?? startedAt.map { now.timeIntervalSince($0) }
            ?? 0
    }

    /// On this iPhone at once; on the watch, once it says it has.
    private func togglePause() {
        if onPhone {
            if PhoneRecorder.shared.paused { PhoneRecorder.shared.resume() } else { PhoneRecorder.shared.pause() }
            return
        }
        guard asking == nil else { return }
        let pausing = !isPaused
        asking = pausing
        askFailed = nil
        Task {
            let done = await Inbox.shared.askWatchToPause(id, paused: pausing)
            asking = nil
            guard !done else { return }
            askFailed = pausing
            try? await Task.sleep(for: .seconds(6))
            if asking == nil { askFailed = nil }
        }
    }

    private func stop() {
        if onPhone {
            PhoneRecorder.shared.stop()
            return
        }
        stopAskedAt = .now
        if !Inbox.shared.askWatchToStop(id) { stopAskedAt = .distantPast }
    }

    private func metaLine(_ startedAt: Date, now: Date) -> String {
        if holding { return String(localized: "Keep holding to stop · let go to keep recording") }
        if let asking { return asking ? String(localized: "Pausing on your watch") : String(localized: "Resuming on your watch") }
        if let askFailed {
            return askFailed
                ? String(localized: "Couldn't reach your watch. Pause it on your wrist")
                : String(localized: "Couldn't reach your watch. Resume it on your wrist")
        }
        if onPhone, PhoneRecorder.shared.interrupted { return String(localized: "Paused while the microphone is in use · carries on after") }
        if let asked = stopAskedAt {
            return now.timeIntervalSince(asked) < 10 ? String(localized: "Stopping on your watch") : String(localized: "Couldn't reach your watch. Stop it on your wrist")
        }
        if isPaused { return String(localized: "Paused · tap to resume, hold to stop") }
        let count = highlightCount
        if sectionOpen {
            return count == 0
                ? String(localized: "Section open")
                : String(localized: "Section open · \(Format.plural(count, .mark))")
        }
        return count == 0
            ? String(localized: "Tap to pause · hold to stop")
            : String(localized: "\(Format.plural(count, .mark)) · tap to pause, hold to stop")
    }

    private var lines: [String] {
        (detail?.blocks ?? [])
            .filter { $0.backchannel != true }
            .suffix(3)
            .map { $0.clean ?? $0.text }
    }

    /// This recording is keeping audio only, with no words coming.
    private var audioOnly: Bool {
        if let detail { return detail.isRecordOnly }
        return AppConfig.shared.isRecordOnly
    }

    private var captions: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(lines.dropLast().enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.summary)
                    .foregroundStyle(Color.ink700)
                    .lineLimit(2)
            }
            if !reduceMotion && !lines.isEmpty {
                // Keeps its place while paused, so nothing below moves.
                Particles().opacity(isPaused ? 0 : 1).frame(height: 96)
            }
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                let blink = reduceMotion || Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
                let prompt = isPaused
                    ? String(localized: "Paused")
                    : audioOnly
                        ? String(localized: "Listening. Audio is saved when you stop")
                        : String(localized: "Listening. Text arrives about a minute behind")
                (Text(lines.last.map(tail) ?? prompt)
                    .foregroundStyle(lines.isEmpty || isPaused ? Color.ink500 : Color.ink50)
                    + Text(isPaused ? "" : "▍").foregroundStyle(Color.jLive.opacity(blink ? 1 : 0)))
                    .font(.caption22)
                    .tracking(-0.22)
                    .lineSpacing(10)
                    .lineLimit(4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeInOut(duration: 0.4), value: lines)
    }

    /// The end of a long paragraph, so the caret always shows.
    private func tail(_ line: String) -> String {
        let limit = line.unicodeScalars.contains { $0.value >= 0x3000 } ? 64 : 150
        guard line.count > limit else { return line }
        let cut = line.suffix(limit)
        let start = cut.firstIndex(of: " ").map { cut.index(after: $0) } ?? cut.startIndex
        return "…" + cut[start...]
    }

    private func poll() async {
        while !Task.isCancelled {
            if let fresh = try? await API.session(id) { detail = fresh }
            try? await Task.sleep(for: .seconds(5))
        }
    }
}

/// Recent input levels for the Live screen's strip, newest last, ten a
/// second: from this iPhone's microphone when it's the one recording, or
/// sent over by the watch while the screen is open and the watch in reach.
@MainActor @Observable
final class LiveLevels {
    static let shared = LiveLevels()
    static let count = 52

    private(set) var levels: [Float] = Array(repeating: 0, count: LiveLevels.count)
    /// Levels are coming in. Not, while the watch is out of reach: the
    /// strip stops and dims rather than pretend it's quiet.
    private(set) var flowing = false
    @ObservationIgnored private var watching: String?
    @ObservationIgnored private var pending: [Float] = []
    @ObservationIgnored private var lastArrival: Date?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    func open(_ id: String) {
        guard watching != id else { return }
        watching = id
        levels = Array(repeating: 0, count: Self.count)
        pending = []
        lastArrival = nil
        flowing = false
        ticker?.cancel()
        ticker = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                self?.step(tick)
                tick += 1
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func close(_ id: String) {
        guard watching == id else { return }
        watching = nil
        ticker?.cancel()
        ticker = nil
    }

    /// From the watch, three at a time.
    func received(_ id: String, _ values: [Float]) {
        guard id == watching else { return }
        pending.append(contentsOf: values)
        if pending.count > 30 { pending.removeFirst(pending.count - 30) }
        lastArrival = .now
    }

    private func step(_ tick: Int) {
        guard let id = watching else { return }
        if PhoneRecorder.shared.sessionID == id {
            if !PhoneRecorder.shared.interrupted, !PhoneRecorder.shared.paused {
                pending.append(PhoneRecorder.shared.takeLevel())
                lastArrival = .now
            }
        } else {
            #if DEBUG
            if ProcessInfo.processInfo.environment["JOTTO_SIMULATE_LIVE"] != nil {
                let t = Double(tick)
                received(id, [Float(max(0, 0.45 + 0.4 * sin(t * 0.5) * sin(t * 0.13) + .random(in: -0.15...0.15)))])
            }
            #endif
            if tick % 50 == 0 { Inbox.shared.askWatchForLevels(id) }
        }
        // One bar a tick; two while catching up after a batch.
        if !pending.isEmpty {
            let take = min(pending.count, pending.count > 6 ? 2 : 1)
            levels.append(contentsOf: pending.prefix(take))
            pending.removeFirst(take)
            levels.removeFirst(levels.count - Self.count)
        }
        let now = lastArrival.map { Date.now.timeIntervalSince($0) < 1.5 } ?? false
        if now != flowing { flowing = now }
    }
}

/// Thin bars as on the watch: the oldest faint on the left, the newest
/// orange on the right. Reads the levels itself, so only it redraws ten
/// times a second.
private struct LevelStrip: View {
    /// Paused: nothing is being heard, so nothing is orange.
    let still: Bool

    var body: some View {
        let source = LiveLevels.shared
        let levels = source.levels
        Canvas { context, size in
            let n = levels.count
            let step = size.width / CGFloat(n)
            for (i, level) in levels.enumerated() {
                let height = max(2, (CGFloat(level) * size.height).rounded())
                let rect = CGRect(x: CGFloat(i) * step + (step - 2) / 2, y: (size.height - height) / 2, width: 2, height: height)
                let age = Double(i) / Double(max(1, n - 1))
                let color = i == n - 1 && !still ? Color.jLive : Color.ink50.opacity(0.22 + 0.78 * age)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
            }
        }
        .frame(width: 260, height: 28)
        .opacity(source.flowing && !still ? 1 : 0.35)
        .animation(.easeOut(duration: 0.3), value: source.flowing)
        .accessibilityHidden(true)
    }
}

/// Grey and orange specks drifting left to right and settling into a line:
/// sound turning into text.
private struct Particles: View {
    private struct Speck {
        let y: Double, speed: Double, phase: Double, size: Double, orange: Bool
    }

    private let specks: [Speck] = (0..<46).map { i in
        var g = SystemRandomNumberGenerator()
        return Speck(
            y: Double.random(in: 0...1, using: &g),
            speed: Double.random(in: 0.08...0.2, using: &g),
            phase: Double(i) / 46,
            size: Double.random(in: 1.5...3, using: &g),
            orange: i % 7 == 0
        )
    }

    var body: some View {
        TimelineView(.animation) { context in
            Canvas { ctx, size in
                let t = context.date.timeIntervalSinceReferenceDate
                for s in specks {
                    let x = (s.phase + t * s.speed).truncatingRemainder(dividingBy: 1)
                    // Spread out on the left, gathering toward the baseline on the right.
                    let spread = 1 - x
                    let y = size.height * (0.85 - (s.y - 0.5) * spread * 1.4 - 0.35 * spread)
                    let alpha = min(1, x * 4) * min(1, (1 - x) * 3)
                    let rect = CGRect(x: x * size.width, y: y, width: s.size, height: s.size)
                    ctx.fill(Circle().path(in: rect),
                             with: .color((s.orange ? Color.jLive : Color.ink500).opacity(alpha * 0.9)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Mark and Section on the Live screen: 44 high, ink-900 with a faint
/// ring; orange while a section is open or just after a mark.
private struct LivePill: View {
    let label: String
    let glyph: Glyph
    let accent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                GlyphView(glyph: glyph, color: accent ? .jLive : .ink50)
                    .frame(width: 15, height: 15)
                Text(label)
                    .font(.scaled(15, .semibold, relativeTo: .subheadline))
                    .foregroundStyle(accent ? Color.jLive : Color.ink50)
                    .contentTransition(.interpolate)
            }
            .padding(.leading, 16)
            .padding(.trailing, 20)
            .frame(height: 44)
            .background(Color.ink900, in: Capsule())
            .overlay(Capsule().strokeBorder(accent ? Color.jLive.opacity(0.6) : Color(white: 0.18), lineWidth: 1))
            .animation(.easeOut(duration: 0.2), value: accent)
        }
        .buttonStyle(PressStyle())
    }
}

/// The breathing dot: a tap pauses and resumes, and holding it for a
/// second stops, like the watch's: a ring fills around it while the finger
/// stays; letting go early keeps recording. Paused, it is grey and still.
private struct HoldToStopDot: View {
    @Binding var holding: Bool
    let paused: Bool
    /// The screen is being pulled down by the same finger.
    let pulling: Bool
    let onTap: () -> Void
    let onStop: () -> Void
    @State private var progress: CGFloat = 0
    @State private var stops = 0
    @State private var press: Task<Void, Never>?
    @State private var ringShown = false

    private static let holdTime = 1.0
    /// The ring waits this long, so a tap doesn't flash it.
    private static let tapTime = 0.2

    var body: some View {
        ZStack {
            if paused {
                Circle().fill(Color.ink800).frame(width: 124, height: 124)
                HStack(spacing: 12) {
                    ForEach(0..<2, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 4).fill(Color.ink50).frame(width: 12, height: 40)
                    }
                }
            } else {
                BreathingDot(size: 124)
            }
        }
        .scaleEffect(holding ? 0.94 : 1)
        .animation(.spring(duration: 0.25), value: holding)
        .overlay {
            ZStack {
                Circle().stroke(Color.ink800, lineWidth: 3).opacity(holding ? 1 : 0)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(paused ? Color.ink50 : Color.jLive, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 144, height: 144)
            .allowsHitTesting(false)
        }
        .contentShape(Circle())
        // Let go once the ring had appeared: that was a hold, called off.
        .onTapGesture { if !ringShown { onTap() } }
        .onChange(of: pulling) { _, now in if now { press?.cancel() } }
        .onLongPressGesture(minimumDuration: Self.holdTime, maximumDistance: 40) {
            stops += 1
            onStop()
        } onPressingChanged: { pressing in
            press?.cancel()
            if pressing {
                ringShown = false
                press = Task {
                    try? await Task.sleep(for: .seconds(Self.tapTime))
                    guard !Task.isCancelled else { return }
                    ringShown = true
                    holding = true
                    withAnimation(.linear(duration: Self.holdTime - Self.tapTime)) { progress = 1 }
                }
            } else {
                holding = false
                withAnimation(.easeOut(duration: 0.2)) { progress = 0 }
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: holding) { _, now in now }
        .sensoryFeedback(.success, trigger: stops)
        .accessibilityElement()
        .accessibilityLabel(paused ? String(localized: "Resume recording") : String(localized: "Pause recording"))
        .accessibilityHint("Hold for a second to stop")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onTap() }
        .accessibilityAction(named: "Stop recording") { onStop() }
    }
}

/// The glyph a little closer to its word than the default.
private struct WhereLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
            configuration.title
        }
    }
}
