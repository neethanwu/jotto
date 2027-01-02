import SwiftUI

/// Getting to a moment hours into a recording: the whole of it as one
/// waveform to drag along, the time to tap and type, and what was said
/// there, so you know before you go. Nothing moves until the button.
struct JumpDrawer: View {
    let player: RecordingPlayer
    let detail: SessionDetail

    @Environment(\.closeDrawer) private var closeDrawer
    @State private var time: Double = 0
    @State private var levels: [Float] = []
    @State private var said: [Paragraphs.Utterance] = []
    /// The digits typed so far; none until a key is pressed.
    @State private var digits = ""
    @FocusState private var typing: Bool

    /// Shorter ones are quick to get around in the player itself.
    static let from: Double = 300

    private var total: Double { player.duration }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    clock
                    Text(place)
                        .font(.meta)
                        .monospacedDigit()
                        .foregroundStyle(Color.jText3)
                }
                Spacer(minLength: 12)
                CircleIconButton(glyph: .close, label: String(localized: "Cancel"), fill: .jSheetFill) { closeDrawer?() }
            }

            JumpBar(levels: levels, total: total, highlights: detail.highlights ?? [], time: time) {
                typing = false
                digits = ""
                time = $0
            }
            .padding(.top, 18)
            HStack {
                Text(Format.clock(0))
                Spacer()
                Text(Format.clock(total))
            }
            .font(.metaSmall)
            .monospacedDigit()
            .foregroundStyle(Color.jText3)
            .padding(.top, 8)
            .accessibilityHidden(true)

            line
                .padding(.top, 20)

            Button {
                player.seek(to: time, play: player.isPlaying)
                closeDrawer?()
            } label: {
                Text("Go to \(Format.clock(time))")
                    .monospacedDigit()
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryPillStyle(height: 52))
            .padding(.top, 20)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .onAppear {
            time = player.time
            levels = JumpTime.overview(player.levels, bars: JumpBar.bars)
            if let r = LocalStore.shared.recordings[detail.id] {
                said = Paragraphs.stitch(r.transcribed).filter { !Paragraphs.isBackchannel($0.text) }
            }
        }
        // Opened before the waveform was worked out.
        .onChange(of: player.levels) { _, now in levels = JumpTime.overview(now, bars: JumpBar.bars) }
        .onChange(of: typing) { _, now in if now { digits = "" } }
        .onChange(of: digits) { _, now in
            let clean = JumpTime.digits(now)
            if clean != now { digits = clean }
            if let typed = JumpTime.seconds(clean) { time = min(typed, total) }
        }
    }

    /// The time, over a field nobody sees: digits come in from the right,
    /// as on a timer, so there's no colon to type.
    private var clock: some View {
        Text(typing && !digits.isEmpty ? JumpTime.shown(digits) : Format.clock(time))
            .font(.scaled(40, .semibold, relativeTo: .largeTitle).monospacedDigit())
            .tracking(-0.8)
            .foregroundStyle(typing && digits.isEmpty ? Color.jText3 : Color.jText)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.bottom, 4)
            .overlay(alignment: .bottom) {
                Line().stroke(typing ? Color.jText : Color.jText4,
                              style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: typing ? [] : [0.1, 4]))
                    .frame(height: 2)
            }
            .overlay {
                TextField("", text: $digits)
                    .keyboardType(.numberPad)
                    .focused($typing)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Time to go to")
                    .accessibilityValue(Format.clock(time))
            }
            .contentShape(Rectangle())
            .onTapGesture { typing = true }
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { $0.move(to: CGPoint(x: 0, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
        }
    }

    /// Of how long, and what time of day it was: on an all-day recording
    /// that's often how you remember it.
    private var place: String {
        guard let r = LocalStore.shared.recordings[detail.id], r.imported == nil else {
            return String(localized: "of \(Format.clock(total))")
        }
        return String(localized: "of \(Format.clock(total)) · recorded at \(Format.time(r.time.date(at: time)))")
    }

    /// Always two lines tall, so the button stays put while you drag.
    private var line: some View {
        let u = said.last { $0.start <= time } ?? said.first
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            if let u {
                Text(Format.clock(u.start))
                    .font(.meta)
                    .monospacedDigit()
                    .foregroundStyle(Color.jText2)
                    .frame(width: 56, alignment: .leading)
            }
            Text(u?.text ?? String(localized: "No words here yet"))
                .font(.reading)
                .foregroundStyle(u == nil ? Color.jText4 : Color.jText)
                .lineSpacing(5)
                .lineLimit(2, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// What's typed, and the waveform made small enough to fit.
enum JumpTime {
    /// Only digits, no leading zeros, and no more than 99:59:59 needs. One
    /// too many pushes the first one out.
    static func digits(_ text: String) -> String {
        let numbers = text.compactMap(\.wholeNumberValue).map(String.init).joined()
        return String(numbers.drop { $0 == "0" }.suffix(6))
    }

    private static func parts(_ digits: String) -> (h: Int, m: Int, s: Int)? {
        guard let n = Int(digits) else { return nil }
        return (n / 10_000, n / 100 % 100, n % 100)
    }

    /// "50000" is 5:00:00. "90" is ninety seconds.
    static func seconds(_ digits: String) -> Double? {
        parts(digits).map { Double($0.h * 3600 + $0.m * 60 + $0.s) }
    }

    /// As typed, so "90" reads 0:90 until it's gone to.
    static func shown(_ digits: String) -> String {
        guard let p = parts(digits) else { return "0:00" }
        return p.h > 0 ? String(format: "%d:%02d:%02d", p.h, p.m, p.s) : String(format: "%d:%02d", p.m, p.s)
    }

    /// How busy each stretch was, in as many bars as fit. Its average, not
    /// its peak: over ten minutes something is always loud, and every bar
    /// would stand as tall as the next.
    static func overview(_ levels: [Float], bars: Int) -> [Float] {
        guard levels.count > bars, bars > 0 else { return levels }
        let means = (0..<bars).map { i -> Float in
            let part = levels[(i * levels.count / bars)..<((i + 1) * levels.count / bars)]
            return part.reduce(0, +) / Float(part.count)
        }
        let top = means.max() ?? 0
        return top > 0 ? means.map { $0 / top } : means
    }
}

/// The whole recording in one width. Tap or drag anywhere on it.
struct JumpBar: View {
    let levels: [Float]
    let total: Double
    let highlights: [Highlight]
    let time: Double
    let move: (Double) -> Void

    static let bars = 64
    private static let marksHeight: CGFloat = 22
    private static let waveHeight: CGFloat = 76
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            ZStack(alignment: .topLeading) {
                marks(width)
                wave.frame(height: Self.waveHeight).offset(y: Self.marksHeight)
                VStack(spacing: 0) {
                    Circle().fill(Color.jText).frame(width: 10, height: 10)
                    Capsule().fill(Color.jText).frame(width: 2, height: Self.waveHeight - 6)
                }
                .scaleEffect(y: dragging ? 1.06 : 1, anchor: .bottom)
                .animation(.spring(duration: 0.2), value: dragging)
                .offset(x: x(time, width) - 5, y: Self.marksHeight - 4)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    dragging = true
                    move(min(max(0, Double(value.location.x / width)), 1) * total)
                }
                .onEnded { _ in dragging = false })
        }
        .frame(height: Self.marksHeight + Self.waveHeight)
        .sensoryFeedback(.selection, trigger: dragging) { _, now in now }
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue(Format.clock(time))
        .accessibilityAdjustableAction { direction in
            let step = max(15, total / 50)
            move(min(max(0, time + (direction == .increment ? step : -step)), total))
        }
    }

    private func x(_ t: Double, _ width: CGFloat) -> CGFloat {
        CGFloat(min(max(0, t / max(total, 0.001)), 1)) * width
    }

    private var wave: some View {
        Canvas { context, size in
            let n = max(levels.count, 1)
            let step = size.width / CGFloat(n)
            let width = max(1.5, step * 0.55)
            for i in 0..<n {
                let level = i < levels.count ? CGFloat(levels[i]) : 0
                let h = max(4, level * (size.height - 20))
                let rect = CGRect(x: CGFloat(i) * step + (step - width) / 2, y: (size.height - h) / 2, width: width, height: h)
                let before = (Double(i) + 0.5) / Double(n) * total <= time
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(before ? .jText : .jWaveRest))
            }
        }
    }

    private func marks(_ width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(highlights) { h in
                GlyphView(glyph: h.isSection ? .brackets : .star, color: .jText)
                    .frame(width: 12, height: 12)
                    .offset(x: min(max(0, x(h.isSection ? h.start : h.at, width) - 6), width - 12), y: 2)
            }
        }
        .allowsHitTesting(false)
    }
}
