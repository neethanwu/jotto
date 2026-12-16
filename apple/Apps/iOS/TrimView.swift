import SwiftUI

/// Cut the start and end off a recording: the whole recording as a
/// waveform in a frame whose two edges are dragged in, the first and last
/// thing kept read out under it, and on Done, one question: trim this
/// recording, or keep it and save the part in between as a new one.
struct TrimView: View {
    let detail: SessionDetail
    /// Done: the recording that now holds the part kept, and whether it's new.
    let finished: (_ id: String, _ isNew: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var start: Double = 0
    @State private var end: Double = 0
    @State private var total: Double = 0
    @State private var levels: [Float] = []
    @State private var said: [Paragraphs.Utterance] = []
    @State private var asking = false
    /// Picked in the drawer: save as new (true) or trim this one (false).
    @State private var choice: Bool?
    @State private var working = false
    @State private var error: String?
    @State private var player = RecordingPlayer()
    /// What the preview plays to, and which of the two buttons started it.
    @State private var playsTo: Double?
    @State private var hearing: Int?

    private var changed: Bool { start > 0.5 || end < total - 0.5 }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    head
                    TrimBar(levels: levels, total: total, start: $start, end: $end,
                            highlights: detail.highlights ?? [], playhead: player.isPlaying ? player.time : nil)
                        .padding(.top, 28)
                        .onChange(of: start) { if player.isPlaying { player.stop() } }
                        .onChange(of: end) { if player.isPlaying { player.stop() } }
                    HStack {
                        Text(Format.clock(start))
                        Spacer()
                        Text(Format.clock(end))
                    }
                    .font(.meta)
                    .foregroundStyle(Color.jText2)
                    .padding(.top, 8)
                    .padding(.horizontal, 4)
                    .accessibilityHidden(true)

                    edges
                        .padding(.top, 28)

                    if gone > 0 {
                        HStack(spacing: 6) {
                            GlyphView(glyph: .star, color: .jText3).frame(width: 13, height: 13)
                            Text(gone == 1
                                 ? String(localized: "\(Format.plural(gone, .highlight)) is in the part that goes")
                                 : String(localized: "\(Format.plural(gone, .highlight)) are in the part that goes"))
                        }
                        .font(.meta)
                        .foregroundStyle(Color.jText3)
                        .padding(.top, 24)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 120)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color.jBg)
        .overlay(alignment: .bottom) { previewBar }
        .drawer(isPresented: $asking) {
            TrimChoice(start: start, end: end, total: total) { asNew in
                choice = asNew
            }
        }
        // Run once the drawer is down, so finishing never races its slide.
        .onChange(of: asking) { _, now in
            if !now, let asNew = choice {
                choice = nil
                run(asNew: asNew)
            }
        }
        .alert("Couldn't trim it", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .task { await load() }
        .onChange(of: player.time) { _, now in
            if player.isPlaying, let playsTo, now >= playsTo { player.stop() }
        }
        .onDisappear { player.stop() }
        .interactiveDismissDisabled(working)
    }

    // MARK: - Pieces

    private var topBar: some View {
        HStack {
            CircleIconButton(glyph: .close, label: String(localized: "Cancel")) { dismiss() }
            Spacer()
            Button {
                player.stop()
                asking = true
            } label: {
                if working {
                    ProgressView().tint(Color.jBg)
                } else {
                    Text("Done")
                }
            }
            .buttonStyle(PrimaryPillStyle(height: 36))
            .disabled(!changed || working)
            .opacity(changed ? 1 : 0.35)
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    /// The recording's own title, with when it was made above it and what
    /// the edges keep under it. The screen says what it does by itself.
    private var head: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(Format.weekdayDayMonth(detail.startedAt)) · \(Format.time(detail.startedAt))")
                .font(.meta)
                .foregroundStyle(Color.jText3)
                .padding(.top, 12)
            Text(detail.title ?? Format.provisionalTitle(detail.startedAt))
                .font(.scaled(28, .bold, relativeTo: .title1))
                .tracking(-0.5)
                .foregroundStyle(Color.jText)
                .lineLimit(2)
                .padding(.top, 6)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLabel("Trim \(detail.title ?? Format.provisionalTitle(detail.startedAt))")
            Text("\(Text(Format.clock(end - start)).foregroundStyle(Color.jText)) kept of \(Format.clock(total))")
                .foregroundStyle(Color.jText3)
                .font(.scaled(17, .semibold, relativeTo: .body).monospacedDigit())
                .contentTransition(.numericText())
                .padding(.top, 8)
        }
    }

    /// The first and last thing kept, each beside the line cut off next
    /// to it, so the edges can be set between two sentences.
    private var edges: some View {
        VStack(alignment: .leading, spacing: 24) {
            edge(String(localized: "Starts with"), lines: [
                said.last { mid($0) < start }.map { ($0, false) },
                said.first { mid($0) >= start && mid($0) <= end }.map { ($0, true) },
            ])
            edge(String(localized: "Ends with"), lines: [
                said.last { mid($0) <= end && mid($0) >= start }.map { ($0, true) },
                said.first { mid($0) > end }.map { ($0, false) },
            ])
        }
    }

    private func edge(_ title: String, lines: [(Paragraphs.Utterance, Bool)?]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.scaled(13, .semibold, relativeTo: .footnote))
                .foregroundStyle(Color.jText2)
            ForEach(Array(lines.compactMap { $0 }.enumerated()), id: \.offset) { _, line in
                let (u, kept) = line
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(Format.clock(u.start))
                        .font(.meta)
                        .foregroundStyle(kept ? Color.jText2 : Color.jText4)
                        .frame(width: 52, alignment: .leading)
                    Text(u.text)
                        .font(.reading)
                        .foregroundStyle(kept ? Color.jText : Color.jText4)
                        .strikethrough(!kept, color: Color.jText4)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(kept ? String(localized: "Kept: \(u.text)") : String(localized: "Cut: \(u.text)"))
            }
            if lines.allSatisfy({ $0 == nil }) {
                Text("Nothing said here")
                    .font(.reading)
                    .foregroundStyle(Color.jText4)
            }
        }
    }

    /// Hear where it starts, or the last few seconds before it ends.
    private var previewBar: some View {
        HStack(spacing: 10) {
            previewButton(String(localized: "Play from \(Format.clock(start))"), playing: player.isPlaying && hearing == 0) {
                play(0, from: start)
            }
            previewButton(String(localized: "Hear the end"), playing: player.isPlaying && hearing == 1) {
                play(1, from: max(start, end - 6))
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .opacity(player.availability == .ready ? 1 : 0)
    }

    private func previewButton(_ label: String, playing: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                Text(label)
                    .font(.label)
                    .monospacedDigit()
            }
            .foregroundStyle(Color.jText)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Color.jFill, in: Capsule())
        }
        .buttonStyle(PressStyle())
    }

    // MARK: - Working

    private var gone: Int {
        (detail.highlights ?? []).filter { $0.at < start || $0.at > end }.count
    }

    private func mid(_ u: Paragraphs.Utterance) -> Double { (u.start + u.end) / 2 }

    private func play(_ which: Int, from: Double) {
        if player.isPlaying {
            player.stop()
            if hearing == which { return }
        }
        hearing = which
        playsTo = end
        player.seek(to: from, play: true)
    }

    private func load() async {
        guard let r = LocalStore.shared.recordings[detail.id] else { return }
        total = Trimmer.length(r)
        end = total
        said = Paragraphs.stitch(r.transcribed).filter { !Paragraphs.isBackchannel($0.text) }
        let files = r.segments.values.sorted { $0.index < $1.index }.compactMap { s -> (url: URL, offset: Double)? in
            let url = AudioFiles.url(session: r.id, index: s.index)
            return FileManager.default.fileExists(atPath: url.path) ? (url, s.offset) : nil
        }
        let length = total
        levels = await Task.detached(priority: .userInitiated) {
            RecordingPlayer.waveform(files: files, total: length, bars: TrimBar.bars)
        }.value
        await player.load(detail)
    }

    private func run(asNew: Bool) {
        working = true
        player.stop()
        Task {
            do {
                let id = try await Trimmer.trim(detail.id, start: start, end: end, asNew: asNew)
                working = false
                finished(id, asNew)
                dismiss()
            } catch {
                working = false
                self.error = error.localizedDescription
            }
        }
    }
}

/// Done's question, as a drawer: how much is kept, a strip of where it
/// sits in the whole, and the two things to do with it, each saying what
/// happens to the original.
private struct TrimChoice: View {
    let start: Double
    let end: Double
    let total: Double
    let pick: (_ asNew: Bool) -> Void

    @Environment(\.closeDrawer) private var closeDrawer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep \(Format.clock(end - start))")
                        .font(.sheetTitle)
                        .tracking(-0.48)
                        .monospacedDigit()
                        .foregroundStyle(Color.jText)
                        .accessibilityAddTraits(.isHeader)
                    Text(cut)
                        .font(.meta)
                        .foregroundStyle(Color.jText3)
                }
                Spacer()
                CircleIconButton(glyph: .close, label: String(localized: "Cancel"), fill: .jSheetFill) { closeDrawer?() }
            }

            strip
                .padding(.top, 18)

            VStack(spacing: 8) {
                option(String(localized: "Save as New Recording"), String(localized: "The \(Format.clock(total)) original stays as it is"),
                       symbol: "plus.square.on.square", asNew: true)
                option(String(localized: "Trim This Recording"), String(localized: "What's cut is deleted for good"),
                       symbol: "scissors", asNew: false, destructive: true)
            }
            .padding(.top, 22)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }

    private var cut: String {
        let head = start, tail = total - end
        if head > 0.5, tail > 0.5 { return String(localized: "Cuts \(Format.clock(head)) from the start, \(Format.clock(tail)) from the end") }
        return head > 0.5 ? String(localized: "Cuts \(Format.clock(head)) from the start") : String(localized: "Cuts \(Format.clock(tail)) from the end")
    }

    /// The whole recording as a thin bar, the part kept in ink.
    private var strip: some View {
        GeometryReader { geo in
            let w = geo.size.width, t = max(total, 0.001)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.jSheetFill)
                Capsule().fill(Color.jText)
                    .frame(width: max(6, w * CGFloat((end - start) / t)))
                    .offset(x: w * CGFloat(start / t))
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    private func option(_ title: String, _ detail: String, symbol: String, asNew: Bool, destructive: Bool = false) -> some View {
        Button {
            pick(asNew)
            closeDrawer?()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(destructive ? Color.jDestructive : Color.jText)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.rowTitle)
                        .foregroundStyle(destructive ? Color.jDestructive : Color.jText)
                    Text(detail)
                        .font(.metaSmall)
                        .foregroundStyle(Color.jText3)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.jSheetFill, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(detail)
    }
}

/// The whole recording as bars, in a frame whose two thick edges are the
/// handles; the part inside is drawn in ink, the parts cut in grey, and
/// the highlights sit above, grey too once they're outside.
struct TrimBar: View {
    let levels: [Float]
    let total: Double
    @Binding var start: Double
    @Binding var end: Double
    let highlights: [Highlight]
    var playhead: Double?

    nonisolated static let bars = 64
    private static let handle: CGFloat = 16
    private static let marksHeight: CGFloat = 22
    private static let waveHeight: CGFloat = 76

    private enum Grip { case start, end }
    @State private var grip: Grip?

    var body: some View {
        GeometryReader { geo in
            let track = max(1, geo.size.width - Self.handle * 2)
            let xs = x(start, track), xe = x(end, track)
            ZStack(alignment: .topLeading) {
                marks(track)
                wave(track)
                    .frame(height: Self.waveHeight)
                    .offset(y: Self.marksHeight)
                frame(xs: xs, xe: xe)
                    .offset(y: Self.marksHeight)
                if let playhead {
                    Rectangle()
                        .fill(Color.jLive)
                        .frame(width: 2, height: Self.waveHeight - 12)
                        .offset(x: x(playhead, track) - 1, y: Self.marksHeight + 6)
                }
                handleForVoiceOver(String(localized: "Start"), value: start, xCenter: xs - Self.handle / 2) { step in
                    start = min(max(0, start + step), end - Trimmer.shortest)
                }
                handleForVoiceOver(String(localized: "End"), value: end, xCenter: xe + Self.handle / 2) { step in
                    end = max(min(total, end + step), start + Trimmer.shortest)
                }
            }
            .contentShape(Rectangle())
            .gesture(drag(track))
        }
        .frame(height: Self.marksHeight + Self.waveHeight)
        .sensoryFeedback(.selection, trigger: grip) { _, now in now != nil }
    }

    private func x(_ t: Double, _ track: CGFloat) -> CGFloat {
        Self.handle + CGFloat(t / max(total, 0.001)) * track
    }

    private func time(_ x: CGFloat, _ track: CGFloat) -> Double {
        Double((x - Self.handle) / track) * total
    }

    private func wave(_ track: CGFloat) -> some View {
        Canvas { context, size in
            let n = max(levels.count, Self.bars)
            let step = track / CGFloat(n)
            let width = max(1.5, step * 0.55)
            for i in 0..<n {
                let level = i < levels.count ? CGFloat(levels[i]) : 0
                let h = max(4, level * (size.height - 20))
                let t = (Double(i) + 0.5) / Double(n) * total
                let rect = CGRect(x: Self.handle + CGFloat(i) * step + (step - width) / 2, y: (size.height - h) / 2, width: width, height: h)
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2),
                             with: .color(t >= start && t <= end ? Color.jText : Color.jWaveRest))
            }
        }
    }

    /// Ink rules along the top and bottom of the part kept, and a grip at each end.
    private func frame(xs: CGFloat, xe: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(Color.jText)
                .frame(width: max(0, xe - xs), height: 3)
                .offset(x: xs)
            Rectangle().fill(Color.jText)
                .frame(width: max(0, xe - xs), height: 3)
                .offset(x: xs, y: Self.waveHeight - 3)
            grip(active: grip == .start).offset(x: xs - Self.handle)
            grip(active: grip == .end).offset(x: xe)
        }
        .allowsHitTesting(false)
    }

    private func grip(active: Bool) -> some View {
        UnevenRoundedRectangle(cornerRadii: .init(topLeading: 6, bottomLeading: 6, bottomTrailing: 6, topTrailing: 6), style: .continuous)
            .fill(Color.jText)
            .frame(width: Self.handle, height: Self.waveHeight)
            .overlay(Capsule().fill(Color.jBg).frame(width: 2.5, height: 20))
            .scaleEffect(y: active ? 1.06 : 1)
            .animation(.spring(duration: 0.2), value: active)
    }

    private func marks(_ track: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(highlights) { h in
                let kept = h.at >= start && h.at <= end
                let color = kept ? Color.jLive : Color.jText5
                if h.isSection {
                    let x0 = x(h.start, track), x1 = max(x0 + 8, x(min(h.end, total), track))
                    Path { p in
                        p.move(to: CGPoint(x: x0, y: 14)); p.addLine(to: CGPoint(x: x0, y: 5)); p.addLine(to: CGPoint(x: x1, y: 5)); p.addLine(to: CGPoint(x: x1, y: 14))
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                } else {
                    GlyphView(glyph: .star, color: color)
                        .frame(width: 14, height: 14)
                        .offset(x: x(h.at, track) - 7, y: 2)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The nearer edge follows the finger; each stops a few seconds short of the other.
    private func drag(_ track: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if grip == nil {
                    let xs = x(start, track) - Self.handle / 2, xe = x(end, track) + Self.handle / 2
                    grip = abs(value.startLocation.x - xs) <= abs(value.startLocation.x - xe) ? .start : .end
                }
                var t = time(value.location.x, track)
                // Close to either end of the recording: right to it.
                if t < total * 0.004 { t = 0 }
                if t > total * 0.996 { t = total }
                switch grip {
                case .start: start = min(max(0, t), end - Trimmer.shortest)
                case .end: end = max(min(total, t), start + Trimmer.shortest)
                case nil: break
                }
            }
            .onEnded { _ in grip = nil }
    }

    private func handleForVoiceOver(_ name: String, value: Double, xCenter: CGFloat, move: @escaping (Double) -> Void) -> some View {
        Color.clear
            .frame(width: 44, height: Self.waveHeight)
            .offset(x: xCenter - 22, y: Self.marksHeight)
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityValue(Format.clock(value))
            .accessibilityAdjustableAction { direction in
                move(direction == .increment ? 5 : -5)
            }
            .allowsHitTesting(false)
    }
}
