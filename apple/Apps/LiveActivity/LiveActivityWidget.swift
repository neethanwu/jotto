import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct JottoLiveActivities: WidgetBundle {
    var body: some Widget { RecordingLiveActivity() }
}

private let orange = Color(red: 1, green: 79 / 255, blue: 0)
private let ink50 = Color(red: 251 / 255, green: 250 / 255, blue: 247 / 255)
private let ink500 = Color(red: 130 / 255, green: 128 / 255, blue: 125 / 255)
private let ink800 = Color(red: 52 / 255, green: 51 / 255, blue: 49 / 255)

struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivity.self) { context in
            LockScreenView(context: context)
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(ink50)
                .widgetURL(Self.url(context))
        } dynamicIsland: { context in
            DynamicIsland {
                // Leading and trailing sit beside the camera; anything in
                // .center goes below it and pushes the rest out of the island.
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 7) {
                            Dot(paused: context.state.paused == true, size: 10)
                            Text(context.state.paused == true
                                 ? String(localized: "Paused")
                                 : String(localized: "recording.inProgress", defaultValue: "Recording"))
                                .font(.system(size: 16, weight: .semibold)).foregroundStyle(ink50)
                        }
                        Text(Self.meta(context, short: true))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(ink500)
                            .lineLimit(1)
                            .padding(.leading, 17)
                    }
                    .fixedSize()
                    .padding(.leading, 6)
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Elapsed(context: context, size: 28)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .padding(.trailing, 6)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        // The latest line once there is one. A Live Activity
                        // can't animate, so no level bars pretending to move.
                        Text(context.state.lastLine.map { "…" + $0 }
                             ?? (context.state.audioOnly == true
                                 ? String(localized: "Listening. Audio is saved when you stop")
                                 : String(localized: "Listening. Text arrives about a minute behind")))
                            .font(.system(size: 14))
                            .foregroundStyle(ink500)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Controls(context: context, compact: true)
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 6)
                }
            } compactLeading: {
                Dot(paused: context.state.paused == true, size: 12).padding(.leading, 4)
            } compactTrailing: {
                Elapsed(context: context, size: 14).frame(width: 50, alignment: .trailing)
            } minimal: {
                Dot(paused: context.state.paused == true, size: 12)
            }
            .widgetURL(Self.url(context))
            .keylineTint(context.state.paused == true ? ink500 : orange)
        }
    }

    static func url(_ context: ActivityViewContext<RecordingActivity>) -> URL? {
        URL(string: "jotto://live/\(context.attributes.sessionID)")
    }

    /// "Since 14:00 · 2 marks"; in the island, "14:00 · 2 marks".
    static func meta(_ context: ActivityViewContext<RecordingActivity>, short: Bool = false) -> String {
        if context.state.watchAway == true {
            return context.state.paused == true ? String(localized: "Resume it on your watch") : String(localized: "Pause it on your watch")
        }
        let time = context.attributes.startedAt.formatted(date: .omitted, time: .shortened)
        let marks = context.state.marks
        if short {
            if marks == 0 { return time }
            return marks == 1
                ? String(localized: "\(time) · 1 mark")
                : String(localized: "\(time) · \(marks) marks")
        }
        if marks == 0 { return String(localized: "Since \(time)") }
        return marks == 1
            ? String(localized: "Since \(time) · 1 mark")
            : String(localized: "Since \(time) · \(marks) marks")
    }
}

private struct LockScreenView: View {
    let context: ActivityViewContext<RecordingActivity>

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Dot(paused: context.state.paused == true, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.paused == true
                         ? String(localized: "Paused")
                         : String(localized: "recording.inProgress", defaultValue: "Recording"))
                        .font(.system(size: 17, weight: .semibold)).foregroundStyle(ink50)
                    Text(RecordingLiveActivity.meta(context))
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(ink500)
                }
                Spacer(minLength: 8)
                Elapsed(context: context, size: 30)
                    .frame(maxWidth: 120, alignment: .trailing)
            }
            // No transcript on the lock screen: anyone can see it.
            Controls(context: context)
        }
        .padding(16)
    }
}

/// Orange while it records; grey with pause bars while it's paused.
private struct Dot: View {
    let paused: Bool
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(paused ? ink800 : orange)
            if paused {
                HStack(spacing: size * 0.11) {
                    ForEach(0..<2, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: size * 0.03).fill(ink50).frame(width: size * 0.11, height: size * 0.36)
                    }
                }
            }
        }
        .frame(width: size, height: size)
    }
}

/// What has been recorded, pauses left out; still while it's paused.
private struct Elapsed: View {
    let context: ActivityViewContext<RecordingActivity>
    let size: CGFloat

    var body: some View {
        text
            .font(.system(size: size, weight: .medium).monospacedDigit())
            .foregroundStyle(context.state.paused == true ? ink500 : ink50)
            .multilineTextAlignment(.trailing)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    private var text: Text {
        if context.state.paused == true, let length = context.state.length {
            let s = max(0, Int(length))
            return Text(verbatim: s >= 3600
                ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                : String(format: "%d:%02d", s / 60, s % 60))
        }
        return Text(context.state.countsFrom ?? context.attributes.startedAt, style: .timer)
    }
}

/// The wordmark, then Mark, Section and Pause, as on the phone's Live
/// screen. Paused, there is only carrying on.
private struct Controls: View {
    let context: ActivityViewContext<RecordingActivity>
    /// Shorter pills in the island, where height is tight.
    var compact = false

    var body: some View {
        HStack(spacing: 8) {
            Image("Wordmark").resizable().scaledToFit().frame(height: 16).accessibilityLabel("jotto")
            Spacer()
            if context.state.paused == true {
                Button(intent: ResumeRecordingIntent(sessionID: context.attributes.sessionID)) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill").font(.system(size: 11, weight: .bold))
                        Text("Resume")
                    }
                }
                .buttonStyle(Pill(accent: false, height: compact ? 30 : 34, light: true))
            } else {
                Button(intent: MarkMomentIntent(sessionID: context.attributes.sessionID)) {
                    HStack(spacing: 6) {
                        Image(systemName: "star.fill").font(.system(size: 11, weight: .bold))
                        Text("Mark")
                    }
                }
                .buttonStyle(Pill(accent: false, height: compact ? 30 : 34))
                Button(intent: ToggleSectionIntent(sessionID: context.attributes.sessionID)) {
                    HStack(spacing: 6) {
                        Brackets().stroke(style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                            .frame(width: 11, height: 11)
                        Text(context.state.sectionOpen ? String(localized: "End section") : String(localized: "Section"))
                    }
                }
                .buttonStyle(Pill(accent: context.state.sectionOpen, height: compact ? 30 : 34))
                Button(intent: PauseRecordingIntent(sessionID: context.attributes.sessionID)) {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(ink50)
                        .frame(width: compact ? 30 : 34, height: compact ? 30 : 34)
                        .background(ink800, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Pause recording")
            }
        }
    }
}

private struct Pill: ButtonStyle {
    let accent: Bool
    let height: CGFloat
    /// The one thing to do: light, as the main button.
    var light = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(accent ? orange : light ? .black : ink50)
            .padding(.horizontal, 12)
            .frame(height: height)
            .background(light ? ink50 : ink800, in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// The [ ] of a section, on the design's 24-unit grid.
private struct Brackets: Shape {
    func path(in rect: CGRect) -> Path {
        let u = rect.width / 24
        var p = Path()
        p.move(to: CGPoint(x: 9 * u, y: 4.5 * u)); p.addLine(to: CGPoint(x: 5.5 * u, y: 4.5 * u))
        p.addLine(to: CGPoint(x: 5.5 * u, y: 19.5 * u)); p.addLine(to: CGPoint(x: 9 * u, y: 19.5 * u))
        p.move(to: CGPoint(x: 15 * u, y: 4.5 * u)); p.addLine(to: CGPoint(x: 18.5 * u, y: 4.5 * u))
        p.addLine(to: CGPoint(x: 18.5 * u, y: 19.5 * u)); p.addLine(to: CGPoint(x: 15 * u, y: 19.5 * u))
        return p
    }
}
