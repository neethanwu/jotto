import AVFoundation
import Foundation
import Testing
@testable import Jotto

/// Parts that reach the iPhone long after the rest: when a recording
/// counts as whole, and what goes out again once it is.
@MainActor
struct LatePartsTests {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    private func part(_ i: Int) -> LocalSegment {
        LocalSegment(index: i, offset: Double(i) * 60, duration: 60, phrases: [])
    }

    /// Four parts made, two here, given up on the others and written out.
    private func short() -> LocalRecording {
        var r = LocalRecording(id: "a", startedAt: start)
        r.endedAt = start.addingTimeInterval(240)
        r.segmentCount = 4
        for i in 0..<2 { r.segments[i] = part(i) }
        r.missing = 2
        r.heardAt = r.endedAt
        r.polishedAt = start.addingTimeInterval(2100)
        r.describedAt = r.polishedAt
        return r
    }

    @Test func oneWithPartsMissingIsNotWholeForADay() {
        let r = short()
        #expect(r.status == "ready")
        #expect(!r.isWhole(at: start.addingTimeInterval(3600)))
        #expect(r.isWhole(at: start.addingTimeInterval(240 + 86_401)))
    }

    @Test func partsThatComeLateStopCountingAsMissing() {
        var r = short()
        let now = start.addingTimeInterval(5400)
        let news1 = r.partArrived(part(2), at: now)
        #expect(news1)
        #expect(r.missing == 1 && r.polishedAt == nil)
        #expect(!r.isWhole(at: now))
        // The title waits for the last of it.
        #expect(r.describedAt != nil)
        // The next can land before the clean-up has run again.
        let news2 = r.partArrived(part(3), at: now)
        #expect(news2)
        #expect(r.missing == 0 && r.isWhole(at: now) && r.allTranscribed)
        #expect(r.describedAt == nil && r.notifiedAt == nil)
    }

    @Test func aPartSentTwiceChangesNothing() {
        var r = short()
        let before = r
        let news3 = r.partArrived(part(1))
        #expect(!news3)
        #expect(r == before)
    }

    /// The watch went out of reach mid-recording and jotto closed it.
    private func presumed() -> LocalRecording {
        var r = short()
        r.segmentCount = 2
        r.missing = 0
        r.endedAt = start.addingTimeInterval(120)
        r.presumedEnded = true
        r.notifiedAt = r.polishedAt
        return r
    }

    @Test func oneStillGoingOnOpensAgain() {
        var r = presumed()
        #expect(!r.isWhole(at: start.addingTimeInterval(3000)))
        let news4 = r.partArrived(part(40), at: start.addingTimeInterval(2500))
        #expect(news4)
        #expect(r.status == "recording" && r.presumedEnded == nil && r.notifiedAt == nil)
    }

    /// Its parts come oldest first: an old one doesn't make it live again.
    @Test func anOldPartOnlyMakesItLonger() {
        var r = presumed()
        let news5 = r.partArrived(part(2), at: start.addingTimeInterval(9000))
        #expect(news5)
        #expect(r.endedAt == start.addingTimeInterval(180) && r.segmentCount == 3)
        #expect(!r.isWhole(at: start.addingTimeInterval(9000)))
    }

    @Test func theWatchsOwnStopSettlesIt() {
        var r = presumed()
        let news6 = r.watchStopped(at: start.addingTimeInterval(240), segmentCount: 4)
        #expect(news6)
        #expect(r.status == "processing" && !r.allTranscribed && r.notifiedAt == nil)
        // An ordinary stop isn't news to anyone.
        var plain = LocalRecording(id: "b", startedAt: start)
        let news7 = plain.watchStopped(at: start.addingTimeInterval(60), segmentCount: 1)
        #expect(!news7)
    }

    /// Tidied before the stop and the rest came: the rest is tidied too.
    @Test func theStopLeavesTheTextToTidyAgain() {
        var r = presumed()
        r.tidiedAt = r.polishedAt
        _ = r.watchStopped(at: start.addingTimeInterval(240), segmentCount: 4)
        #expect(r.tidiedAt == nil)
    }

    /// 1.4.0 closed it for being quiet and didn't say so.
    @Test func oneClosedByAnEarlierJottoIsHandedOnAgain() {
        var r = presumed()
        r.presumedEnded = nil
        let news = r.partArrived(part(2), at: start.addingTimeInterval(90_000))
        #expect(news)
        #expect(r.segmentCount == 3 && r.endedAt == start.addingTimeInterval(180) && r.notifiedAt == nil)
    }

    @Test func aTrimmedOneTakesNoMoreParts() {
        var r = short()
        #expect(!Trimmer.canTrim({ var n = r; n.heardAt = .now; return n }()))
        r = Trimmer.cut(r, from: 10, to: 100, id: r.id).0
        #expect(!r.takes(0) && !r.takes(7))
        let before = r
        let news = r.partArrived(part(7))
        #expect(!news && r == before)
    }

    /// The part can come before word of its recording: it waits.
    @Test func aPartOfAnUnknownRecordingIsKept() throws {
        let id = UUID().uuidString.lowercased()
        let file = URL.temporaryDirectory.appending(path: "\(id).m4a")
        try AudioSamples.tone(at: file, seconds: 2)
        #expect(LateParts.hold(file, session: id, index: 7, recordedAt: start.timeIntervalSince1970 + 420, duration: 2))
        LateParts.place(id)
        #expect(LateParts.held(id).map(\.index) == [7])
        defer { LocalStore.shared.delete(id) }
        LocalStore.shared.update(id, startedAt: start) { $0.recordOnly = true }
        LateParts.place(id)
        #expect(LateParts.held(id).isEmpty)
        #expect(LocalStore.shared.recordings[id]?.segments[7]?.offset == 420)
        try? FileManager.default.removeItem(at: AudioFiles.directory.appending(path: id))
    }

    @Test func oneMadeOnThisIPhoneWaitsForNoWatch() {
        var r = presumed()
        r.onPhone = true
        #expect(r.isWhole(at: start.addingTimeInterval(3000)))
    }

    @Test func recordingsSavedBeforeStillLoad() throws {
        let data = try JSONEncoder().encode(short())
        let old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(old["presumedEnded"] == nil && old["askedForRestAt"] == nil)
        #expect(try JSONDecoder().decode(LocalRecording.self, from: data) == short())
    }

    @Test func handedOnAgainOnlyWhereItWent() {
        let defaults = UserDefaults.standard
        let key = "handedOn.late-parts-test"
        defer { defaults.removeObject(forKey: key) }
        defaults.set(["a", "b"], forKey: key)
        HandedOn.forget("a")
        #expect(defaults.stringArray(forKey: key) == ["b"])
    }

    // MARK: Left on the watch

    @Test func whatNothingIsSendingIsFound() throws {
        let dir = URL.temporaryDirectory.appending(path: "stranded-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (old, new) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        func audio(_ name: String) throws -> URL {
            let url = dir.appending(path: "\(name).m4a")
            try AudioSamples.tone(at: url, seconds: 2)
            return url
        }
        // From 1.4.0: no note. Then one failed, one on its way, one being
        // written, and a note whose audio has arrived and gone.
        _ = try audio("\(old)-007")
        for name in ["\(new)-000", "\(new)-001"] {
            try JSONSerialization.data(withJSONObject: ["session": new, "index": 0]).write(to: StrandedParts.note(for: audio(name)))
        }
        _ = try audio("\(new)-002")
        let stale = dir.appending(path: "\(new)-009.json")
        try Data("{}".utf8).write(to: stale)
        // Cut off as jotto was closed: not audio anyone can open.
        try Data([0, 1, 2]).write(to: dir.appending(path: "\(old)-008.m4a"))

        let found = StrandedParts.find(in: dir, sending: ["\(new)-001.m4a"], recording: new)
        #expect(Set(found.map { $0.url.lastPathComponent }) == ["\(old)-007.m4a", "\(new)-000.m4a"])
        let before = try #require(found.first { $0.url.lastPathComponent.hasPrefix(old) })
        #expect(before.about["index"] as? Int == 7 && before.about["recordedAt"] is Double)
        #expect(abs((before.about["duration"] as? Double ?? 0) - 2) < 0.1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
    }
}

/// Half a second in, half a second of a tone; near silence otherwise.
enum AudioSamples {
    static func tone(at url: URL, seconds: Double, rate: Double = 16_000) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let count = AVAudioFrameCount(seconds * rate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
        buffer.frameLength = count
        for k in 0..<Int(count) {
            let t = Double(k) / rate
            buffer.floatChannelData![0][k] = (0.5..<1).contains(t) ? Float(0.5 * sin(2 * .pi * 440 * t)) : 0
        }
        try file.write(from: buffer)
        file.close()
    }

    /// When each tone begins.
    static func onsets(_ url: URL) throws -> [Double] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 160))
        var found: [Double] = [], on = false, at = 0.0
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: 160)
            guard buffer.frameLength > 0 else { break }
            let loud = (0..<Int(buffer.frameLength)).contains { abs(buffer.floatChannelData![0][$0]) > 0.2 }
            if loud, !on { found.append(at) }
            on = loud
            at += Double(buffer.frameLength) / file.processingFormat.sampleRate
        }
        return found
    }
}

/// A recording's parts as one file, without encoding them again.
struct AudioJoinerTests {
    private func joined(_ offsets: [Double], seconds: Double = 3, rates: [Double] = [16_000]) throws -> (onsets: [Double], length: Double) {
        let dir = URL.temporaryDirectory.appending(path: "join-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let parts = try offsets.enumerated().map { i, offset in
            let url = dir.appending(path: "\(i).m4a")
            try AudioSamples.tone(at: url, seconds: seconds, rate: rates[i % rates.count])
            return AudioJoiner.Part(url: url, offset: offset)
        }
        let out = dir.appending(path: "out.m4a")
        try AudioJoiner.join(parts, to: out)
        let file = try AVAudioFile(forReading: out)
        return (try AudioSamples.onsets(out), Double(file.length) / file.processingFormat.sampleRate)
    }

    private func check(_ offsets: [Double]) throws {
        let result = try joined(offsets)
        #expect(result.onsets.count == offsets.count)
        for (got, offset) in zip(result.onsets, offsets) { #expect(abs(got - offset - 0.5) < 0.07) }
        #expect(abs(result.length - offsets.last! - 3) < 0.1)
    }

    @Test func partsEndToEndStayInTime() throws { try check((0..<40).map { Double($0) * 3.01 }) }
    @Test func gapsStayGaps() throws { try check([0, 3, 12.5, 15.5, 60]) }
    @Test func aFirstPartThatNeverCameLeavesItsTime() throws { try check([30, 33]) }
    @Test func oneIsEnough() throws { try check([0]) }

    /// Clocks that say parts overlap: nothing recorded is dropped.
    @Test func overlappingPartsAreAllKept() throws {
        let result = try joined([0, 1, 2])
        #expect(result.onsets.count == 3)
        #expect(result.length > 8.7)
    }

    @Test func partsThatDifferAreLeftToBeEncoded() {
        #expect(throws: AudioJoiner.Failure.self) { try joined([0, 3], rates: [16_000, 24_000]) }
    }
}
