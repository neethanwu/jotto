import AVFoundation
import Foundation
import Testing
@testable import Jotto

/// Pauses leave no time behind: everything in a recording is placed by what
/// was recorded, on the watch, here, and in word of it between the two.
@MainActor
struct PauseTests {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)
    private func at(_ s: Double) -> Date { start.addingTimeInterval(s) }

    /// Recorded 0-30, paused to 90, recorded to 110, paused to 140.
    private func twice() -> RecordedTime {
        var t = RecordedTime(startedAt: start)
        t.pause(at: at(30)); t.resume(at: at(90))
        t.pause(at: at(110)); t.resume(at: at(140))
        return t
    }

    @Test func pausesAreLeftOut() {
        let t = twice()
        #expect(t.pauses == [.init(at: 30, seconds: 60), .init(at: 50, seconds: 30)])
        for (clock, recorded) in [(10.0, 10.0), (30, 30), (60, 30), (90, 30), (100, 40), (120, 50), (155, 65)] {
            #expect(t.offset(of: at(clock)) == recorded)
        }
        #expect(t.offset(of: at(-5)) == 0)
    }

    @Test func itStandsStillWhilePaused() {
        var t = RecordedTime(startedAt: start)
        t.pause(at: at(30))
        #expect(t.offset(of: at(5000)) == 30 && t.offset(of: at(20)) == 20)
        // A second tap that raced the first changes nothing.
        let before = t
        t.pause(at: at(40))
        #expect(t == before)
    }

    @Test func theClockComesBackFromIt() {
        let t = twice()
        #expect(t.date(at: 10) == at(10) && t.date(at: 40) == at(100) && t.date(at: 65) == at(155))
        #expect(t.changedAt == at(140))
    }

    @Test func itSurvivesTheTripFromTheWatch() {
        var t = twice()
        #expect(RecordedTime(t.message, startedAt: start) == t)
        t.pause(at: at(200))
        #expect(RecordedTime(t.message, startedAt: start) == t)
        #expect(PropertyListSerialization.propertyList(t.message, isValidFor: .binary))
        // A watch on 1.4 says nothing of pauses.
        #expect(RecordedTime(["kind": "finish"], startedAt: start) == nil)
    }

    @Test func wordOfItInAnyOrderEndsTheSame() {
        var first = RecordedTime(startedAt: start)
        first.pause(at: at(30))
        var second = first
        second.resume(at: at(90))
        for order in [[first, second], [second, first], [first, second, first, second]] {
            var r = LocalRecording(id: "a", startedAt: start)
            for t in order { _ = r.take(t, at: at(91)) }
            #expect(!r.isPaused && r.elapsed(at: at(110)) == 50)
        }
    }

    @Test func aStopLeavesOnlyWhatWasRecorded() throws {
        var r = LocalRecording(id: "a", startedAt: start)
        _ = r.take(twice(), at: at(140))
        _ = r.watchStopped(at: at(65), segmentCount: 3, pauses: twice().pauses, stopped: at(155))
        #expect(r.elapsed() == 65 && r.endedByClock == at(155) && !r.isPaused)
        // Late word of a pause doesn't touch one that's over.
        var late = twice()
        late.pause(at: at(150))
        let news = r.take(late)
        #expect(!news && !r.isPaused)
        #expect(try JSONDecoder().decode(LocalRecording.self, from: JSONEncoder().encode(r)) == r)
    }

    /// Given up on while paused, then resumed on the watch.
    @Test func oneTakenForOverGoesOnWhenResumed() {
        var t = RecordedTime(startedAt: start)
        t.pause(at: at(30))
        var r = LocalRecording(id: "a", startedAt: start)
        _ = r.take(t, at: at(31))
        r.endedAt = at(30); r.segmentCount = 1; r.presumedEnded = true; r.polishedAt = at(50_000)
        t.resume(at: at(60_000))
        let news = r.take(t, at: at(60_001))
        #expect(news && !r.isEnded && r.polishedAt == nil)
        #expect(r.elapsed(at: at(60_010)) == 40)
    }

    /// The phone was away when it was paused, and had closed it by then.
    @Test func wordOfAPauseHoursLateOpensItAgain() {
        var t = RecordedTime(startedAt: start)
        t.pause(at: at(30))
        var r = LocalRecording(id: "a", startedAt: start)
        r.endedAt = at(30); r.segmentCount = 1; r.presumedEnded = true
        let news = r.take(t, at: at(7_200))
        #expect(news && r.isPaused && r.elapsed(at: at(7_300)) == 30)
    }

    @Test func aPauseToldTwiceLeavesALaterSectionOpen() {
        let id = UUID().uuidString.lowercased()
        let began = Date.now.addingTimeInterval(-200)
        defer {
            LocalStore.shared.delete(id)
            Library.shared.remove(id)
        }
        var t = RecordedTime(startedAt: began)
        t.pause(at: began.addingTimeInterval(100))
        let paused = t
        t.resume(at: began.addingTimeInterval(110))
        Pipeline.shared.pauseChanged(id, to: paused)
        Pipeline.shared.pauseChanged(id, to: t)
        Pipeline.shared.toggleSection(id, startedAt: began)
        #expect(abs((Pipeline.shared.openSections[id] ?? 0) - 190) < 2)
        Pipeline.shared.pauseChanged(id, to: paused)
        #expect(Pipeline.shared.openSections[id] != nil)
        // A real one ends it where it stood.
        t.pause()
        Pipeline.shared.pauseChanged(id, to: t)
        #expect(Pipeline.shared.openSections[id] == nil)
        #expect(LocalStore.shared.recordings[id]?.sections?.count == 1)
    }

    /// A part's place leaves pauses out, so how recent it is goes by the clock.
    @Test func aPartAfterALongPauseIsRecent() {
        var r = LocalRecording(id: "a", startedAt: start)
        r.endedAt = at(30); r.segmentCount = 1; r.presumedEnded = true
        r.segments[0] = LocalSegment(index: 0, offset: 0, duration: 30, phrases: [])
        let news = r.partArrived(LocalSegment(index: 1, offset: 30, duration: 60), until: at(9_060), at: at(9_070))
        #expect(news && !r.isEnded)
    }

    @Test func aTrimKnowsTheTimeOfDay() {
        var r = LocalRecording(id: "a", startedAt: start)
        r.segments[0] = LocalSegment(index: 0, offset: 0, duration: 30, phrases: [])
        r.segments[1] = LocalSegment(index: 1, offset: 30, duration: 35, phrases: [])
        r.pauses = [.init(at: 30, seconds: 60)]
        r.endedAt = at(65); r.stoppedAt = at(125); r.segmentCount = 2
        let late = Trimmer.cut(r, from: 40, to: 60, id: "b").0
        #expect(late.startedAt == at(100) && late.elapsed() == 20 && late.pauses == nil)
        let across = Trimmer.cut(r, from: 20, to: 60, id: "c").0
        #expect(across.startedAt == at(20) && across.pauses == [.init(at: 10, seconds: 60)])
    }

    @Test func pausedRecordingsOutliveTheApp() {
        defer { PausedRecording.clear() }
        PausedRecording(session: UUID(), time: twice(), parts: 4, marks: 2).save()
        let back = PausedRecording.load()
        #expect(back?.time == twice() && back?.parts == 4 && back?.marks == 2)
    }

    /// The writer, fed as the microphone would, around a pause.
    @Test func partsAfterAPauseFollowOnDirectly() throws {
        final class Closed: @unchecked Sendable { var all: [(Int, Double)] = [] }
        let closed = Closed()
        var time = RecordedTime(startedAt: .now)
        let clock = RecordedClock(time)
        let writer = SegmentWriter(
            directory: URL.temporaryDirectory.appending(path: "pause-\(UUID().uuidString)"), sessionID: UUID(), from: 3,
            onSegmentClosed: { closed.all.append(($0.index, clock.offset(of: $0.startedAt))) }, onError: { _ in })
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        buffer.frameLength = 1600
        writer.append(buffer)
        Thread.sleep(forTimeInterval: 0.1)
        writer.finish()
        time.pause(); clock.set(time)
        let paused = time.offset()
        Thread.sleep(forTimeInterval: 0.4)
        // The first sound comes a moment before the resume is noted.
        writer.append(buffer)
        time.resume(); clock.set(time)
        let count = writer.finish()
        #expect(count == 5 && closed.all.map(\.0) == [3, 4])
        #expect(closed.all.last?.1 == paused)
    }
}
