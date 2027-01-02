import Foundation

/// One recording as the phone keeps it when it does the work itself:
/// the watch's segments, what was heard in each, and what came of it.
/// Stored as Documents/Recordings/<id>.json; audio stays in Documents/Sessions.
struct LocalRecording: Codable, Identifiable, Hashable {
    let id: String
    let startedAt: Date
    var endedAt: Date?
    /// How many segments the watch says it made; known once it stops.
    var segmentCount: Int?
    var segments: [Int: LocalSegment] = [:]
    /// Clean text by raw paragraph text, so it survives re-layout.
    var clean: [String: String] = [:]
    /// The same paragraphs tidied by the on-device model (`Editor`), by
    /// raw text; the rule-based text where its answer didn't hold up.
    var tidy: [String: String]?
    /// Set once every paragraph has been through `Editor`.
    var tidiedAt: Date?
    var title: String?
    var titleByUser = false
    /// The title is the name of the calendar event it was made in
    /// (Settings → Calendar), not one written from the words: a title
    /// jotto writes later is kept as a suggestion instead of replacing it.
    var titleFromCalendar: Bool?
    var titleSuggestions: [String] = []
    var summary: String?
    /// Highlights, as seconds from the start.
    var marks: [Double] = []
    /// Stretches marked with [ ]. Optional so recordings saved earlier still load.
    var sections: [MarkedSection]?
    /// Set when clean-up is done; the recording is then ready.
    var polishedAt: Date?
    /// Set once a title and summary have been written (may lag polish:
    /// the on-device model is rate-limited in the background).
    var describedAt: Date?
    /// Titles asked for and not written, counting only failures that
    /// would come round again; after a few it keeps its plain name.
    var describeTries: Int?
    /// The language it was heard in (a locale identifier), decided from
    /// the first part; nil until then. `mixed` for the experiment that
    /// runs every language and keeps the surest, stretch by stretch.
    var locale: String?
    static let mixed = "mixed"
    /// When the watch last said anything about it (started, a part, a mark).
    var heardAt: Date?
    /// When the "ready" notice went out (or was skipped), so it goes once.
    var notifiedAt: Date?
    /// When the notice asking to open jotto went out (time ran out out of
    /// sight with parts still to hear), so it goes once.
    var askedToOpenAt: Date?
    /// Segments given up on after the recording ended (see `Pipeline`).
    var missing: Int = 0
    /// Ended by jotto, not by the watch: nothing was heard from it for
    /// half an hour (`Pipeline.closeAbandoned`). It may still be recording,
    /// out of reach. Optional so recordings saved earlier still load.
    var presumedEnded: Bool?
    /// Trimmed in place: its parts are numbered and timed afresh, so one
    /// the watch still sends has no place in it.
    var trimmedInPlace: Bool?
    /// When the notice went out saying some of it is still on the watch.
    var askedForRestAt: Date?
    /// The transcript as the test server made it, for recordings imported
    /// from it (speakers and its polish included). Nil for the phone's own.
    var imported: [TranscriptBlock]?
    /// Where it was said, as this iPhone followed it (Settings → Places):
    /// the first place, then one more each time it moved a few hundred
    /// metres. Nil when places were off. Kept on this iPhone.
    var places: [PlaceMark]?
    /// Recorded on this iPhone rather than the watch.
    var onPhone: Bool?
    /// Saved from part of another recording (Trim → Save as New): when
    /// that one started, so the timeline can say where this came from.
    var trimmedFrom: Date?
    /// Recorded with transcription off (Settings → Processing → Record
    /// only): the audio is kept, with no transcript or title from text.
    /// Optional so recordings saved earlier still load.
    var recordOnly: Bool?
    /// Was audio only, and is being transcribed on its own (⋯ →
    /// Transcribe): its audio is kept until that has given it text.
    var keepsAudio: Bool?
    /// Its pauses, and when the one going on began (on the watch or here).
    /// Every offset here leaves them out (`RecordedTime`), and so does
    /// `endedAt`: the start plus what was recorded. Optional so recordings
    /// saved earlier still load.
    var pauses: [RecordedTime.Pause]?
    var pausedAt: Date?
    /// When it was stopped, by the clock, if it was ever paused.
    var stoppedAt: Date?

    struct MarkedSection: Codable, Hashable {
        let start: Double
        let end: Double
    }

    var isEnded: Bool { endedAt != nil }
    var isRecordOnly: Bool { recordOnly == true }
    var isPaused: Bool { pausedAt != nil && !isEnded }
    var time: RecordedTime { RecordedTime(startedAt: startedAt, pauses: pauses ?? [], pausedAt: pausedAt) }
    /// When it ended by the clock.
    var endedByClock: Date? { stoppedAt ?? endedAt }

    /// Seconds recorded so far, or in all; pauses left out.
    func elapsed(at now: Date = .now) -> TimeInterval {
        endedAt.map { $0.timeIntervalSince(startedAt) } ?? time.offset(of: now)
    }

    /// Later than what is known of it, and it hasn't been stopped.
    func isNews(_ new: RecordedTime) -> Bool {
        new.step > time.step && (!isEnded || presumedEnded == true)
    }

    /// Paused or resumed, as the recorder tells it. Word of it can come
    /// twice and out of order: only what's newer counts. Returns whether a
    /// recording taken for over turns out to be going on.
    mutating func take(_ new: RecordedTime, at now: Date = .now) -> Bool {
        guard isNews(new) else { return false }
        pauses = new.pauses
        pausedAt = new.pausedAt
        heardAt = now
        guard isEnded, now.timeIntervalSince(new.changedAt) < (new.isPaused ? Pipeline.pausedFor : Pipeline.abandonedAfter) else { return false }
        goOn()
        return true
    }

    /// Only closed for being quiet, and still going on.
    private mutating func goOn() {
        endedAt = nil
        segmentCount = nil
        presumedEnded = nil
        polishedAt = nil
        tidiedAt = nil
        startOver()
    }

    /// Ended as far as this iPhone can tell, with some of it probably
    /// still on the watch: not to be called finished yet.
    var awaitsWatch: Bool {
        isEnded && onPhone != true && imported == nil && (presumedEnded == true || missing > 0)
    }

    /// Whether it can go out as finished: all of it, or what there is a
    /// day after the watch last sent any, when the rest is hardly coming.
    func isWhole(at now: Date = .now) -> Bool {
        guard awaitsWatch, let endedAt else { return true }
        return now.timeIntervalSince(max(endedAt, heardAt ?? endedAt)) > Self.restIsExpectedFor
    }
    static let restIsExpectedFor: TimeInterval = 86_400

    /// Whether a part with this number is still wanted.
    func takes(_ index: Int) -> Bool { trimmedInPlace != true && segments[index] == nil }

    /// A part has come from the watch (or this iPhone's microphone).
    /// Returns whether it is news to a recording already written out
    /// without it, which then has to be handed on again.
    /// `until` is when it was recorded to, by the clock.
    mutating func partArrived(_ segment: LocalSegment, until: Date? = nil, at now: Date = .now) -> Bool {
        guard takes(segment.index) else { return false }
        // More than it was thought to have: closed for being quiet by
        // 1.4.0 or before, which didn't say so.
        if isEnded, onPhone != true, imported == nil, let count = segmentCount, segments.count >= count { presumedEnded = true }
        let wasAwaited = awaitsWatch
        segments[segment.index] = segment
        if let count = segmentCount, missing > 0 { missing = max(0, count - segments.count) }
        if presumedEnded == true, let ended = endedAt {
            let partEnd = startedAt.addingTimeInterval(segment.offset + segment.duration)
            if now.timeIntervalSince(until ?? time.date(at: segment.offset + segment.duration)) < Pipeline.abandonedAfter {
                // Only just recorded: it was going on all along.
                goOn()
            } else {
                endedAt = max(ended, partEnd)
                segmentCount = segments.count
            }
        }
        // Cleaned up already (the watch was out of reach): again, with it.
        if polishedAt != nil {
            polishedAt = nil
            tidiedAt = nil
        }
        guard wasAwaited else { return false }
        startOver()
        return true
    }

    /// The watch has said it stopped. Returns whether that is news to a
    /// recording already written out as ended.
    /// `ended` leaves the pauses out; `stopped` is by the clock.
    mutating func watchStopped(at ended: Date, segmentCount count: Int, pauses made: [RecordedTime.Pause]? = nil, stopped: Date? = nil) -> Bool {
        if let made { pauses = made.isEmpty ? nil : made }
        pausedAt = nil
        stoppedAt = pauses == nil ? nil : stopped
        let wasPresumed = presumedEnded == true
        presumedEnded = nil
        endedAt = ended
        segmentCount = count
        if missing > 0 { missing = max(0, count - segments.count) }
        guard wasPresumed else { return false }
        polishedAt = nil
        tidiedAt = nil
        askedForRestAt = nil
        startOver()
        return true
    }

    /// Its notice is due afresh and, once all of it is here, the title
    /// jotto wrote from part of it (not for every part that comes: the
    /// on-device model only writes so many).
    private mutating func startOver() {
        notifiedAt = nil
        if !awaitsWatch, !titleByUser { describedAt = nil }
    }

    /// Whether it keeps its audio only is settled once, by what
    /// Processing says the first time this iPhone hears of it: at its
    /// start, or with its first part or its stop when those come first
    /// (the watch was out of reach). Changing the setting later doesn't
    /// reach back into a recording already under way.
    mutating func settleMode(recordOnly now: Bool) {
        guard recordOnly == nil, segments.isEmpty, imported == nil else { return }
        recordOnly = now
    }

    /// All of its audio is on this iPhone: it has ended, and every part
    /// is here or known never to be coming (lost on the watch).
    var audioIsAllHere: Bool {
        endedAt != nil && (segmentCount.map { segments.count + missing >= $0 } ?? true)
    }

    /// Transcribed on its own after being audio only, and now all heard.
    /// With text, it is an ordinary recording from here. With none and
    /// nothing failed (nobody spoke), it is audio only again, as it was.
    /// With none because parts failed, it stays as it is, audio kept, for
    /// "Try again".
    mutating func settleTranscribedLater() {
        guard keepsAudio == true else { return }
        let heard = segments.values.contains { !($0.phrases ?? []).isEmpty }
        let failed = segments.values.contains { $0.failed != nil }
        if heard {
            keepsAudio = nil
        } else if !failed {
            keepsAudio = nil
            recordOnly = true
            locale = nil
            for i in segments.keys { segments[i]?.phrases = [] }
        }
    }

    /// Written out with Tidying and titles off: finished as it is. Turning
    /// it on later doesn't reach back; Transcribe again does it over.
    mutating func settleWithoutWriting(at now: Date = .now) {
        tidiedAt = now
        describedAt = now
    }

    /// Paragraphs were laid out differently: what a model tidied before is
    /// tidied again. One never meant to be stays finished.
    mutating func tidyAgain() {
        if tidy != nil { tidiedAt = nil }
    }

    var highlights: [Highlight] {
        (marks.map(Highlight.moment(at:)) + (sections ?? []).map { Highlight.section(from: $0.start, to: $0.end) })
            .sorted { $0.at < $1.at }
    }
    var transcribed: [LocalSegment] { segments.values.filter { $0.phrases != nil }.sorted { $0.index < $1.index } }

    var status: String {
        if endedAt == nil { return "recording" }
        return polishedAt == nil ? "processing" : "ready"
    }

    /// Every segment the watch made has been heard (or given up on).
    var allTranscribed: Bool {
        guard let segmentCount else { return false }
        let done = segments.values.filter { $0.phrases != nil || $0.failed != nil }.count
        return done + missing >= segmentCount
    }
}

struct LocalSegment: Codable, Hashable {
    let index: Int
    /// Seconds from the start of the recording.
    let offset: Double
    let duration: Double
    /// Nil until transcribed.
    var phrases: [Phrase]?
    var failed: String?
    /// Already had its one more go after failing (`Pipeline.retryFailedOnce`).
    var retried: Bool?
}

/// Where part of a recording was said: a fix from this iPhone and, once
/// looked up with Apple, its name ("Lumen Café", "Fumin Road") and city.
struct PlaceMark: Codable, Hashable {
    /// Seconds from the start of the recording.
    let at: Double
    var latitude: Double
    var longitude: Double
    /// Metres either way.
    var accuracy: Double
    var name: String?
    var city: String?
    /// Looked up and Apple had no name for it (open sea), so it isn't asked again.
    var nameless: Bool?
    /// Which way of naming it was named by (`Places.naming`); nil for the first.
    var naming: Int?

    var isLookedUp: Bool { (name != nil || nameless == true) && (naming ?? 1) >= Places.naming }
}

/// A stretch of speech, in seconds from the start of its segment.
struct Phrase: Codable, Hashable {
    let start: Double
    let end: Double
    let text: String
    /// Who said it, when a service with your own key tells speakers apart.
    /// Numbered per part: parts are heard separately.
    var speaker: String? = nil
}
