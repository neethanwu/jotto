import Foundation
import Testing
@testable import Jotto

/// Who does which job: hearing and writing are picked apart, since some
/// services only hear and some only write.
struct JobsTests {
    @Test func elevenLabsOnlyHears() {
        #expect(Cloud.Service.elevenLabs.hears)
        #expect(!Cloud.Service.elevenLabs.writes)
        #expect(Cloud.Service.elevenLabs.does(.transcribe))
        #expect(!Cloud.Service.elevenLabs.does(.write))
    }

    @Test func theOthersDoBoth() {
        for service in Cloud.Service.allCases where service != .elevenLabs {
            #expect(service.does(.transcribe) && service.does(.write), "\(service)")
        }
    }

    /// A named service takes one key for both jobs; "Other service" has
    /// an address for each job, so a key for each.
    @Test func keysAreSharedExceptAtAnAddress() {
        #expect(Cloud.account(.openRouter, for: .transcribe) == Cloud.account(.openRouter, for: .write))
        #expect(Cloud.account(.bailian, for: .transcribe) == Cloud.account(.bailian, for: .write))
        #expect(Cloud.account(.compatible, for: .transcribe) != Cloud.account(.compatible, for: .write))
        // Where keys saved before 1.2 already are.
        #expect(Cloud.account(.openRouter, for: .transcribe) == "openRouter")
        #expect(Cloud.account(.compatible, for: .transcribe) == "compatible")
    }

    // MARK: Settings saved before 1.2, when one switch sent both jobs out

    @Test func ownKeyBeforeMeansBothJobsOnTheService() {
        let moved = AppConfig.sources(transcribeWith: nil, writeWith: nil, usedOwnKey: true)
        #expect(moved.transcribe == .service)
        #expect(moved.write == .service)
    }

    @Test func onThisIPhoneBeforeStaysOnThisIPhone() {
        let moved = AppConfig.sources(transcribeWith: nil, writeWith: nil, usedOwnKey: false)
        #expect(moved.transcribe == .phone)
        #expect(moved.write == .phone)
    }

    @Test func whatWasPickedSinceWins() {
        let moved = AppConfig.sources(transcribeWith: "off", writeWith: "service", usedOwnKey: false)
        #expect(moved.transcribe == .off)
        #expect(moved.write == .service)
    }

    /// Transcript only: writing can be off on its own, and stays off.
    @Test func writingCanBeOff() {
        let moved = AppConfig.sources(transcribeWith: "phone", writeWith: "off", usedOwnKey: true)
        #expect(moved.transcribe == .phone)
        #expect(moved.write == .off)
    }

    /// One written out while it was off is finished, and a new layout of
    /// its paragraphs doesn't hand it to a model later.
    @Test func whatWasWrittenOutWithItOffStaysAsItIs() {
        var r = LocalRecording(id: "a", startedAt: .now)
        r.settleWithoutWriting()
        r.tidyAgain()
        #expect(r.tidiedAt != nil && r.describedAt != nil)
    }

    @Test func whatAModelTidiedIsTidiedAgainWhenLaidOutAnew() {
        var r = LocalRecording(id: "a", startedAt: .now)
        r.tidy = ["Um, hello.": "Hello."]
        r.tidiedAt = .now
        r.tidyAgain()
        #expect(r.tidiedAt == nil)
    }

    /// A value this version doesn't know falls back to what the old switch said.
    @Test func anUnknownValueFallsBack() {
        #expect(AppConfig.sources(transcribeWith: "elsewhere", writeWith: nil, usedOwnKey: true).transcribe == .service)
    }

    // MARK: Addresses

    @Test func knownServicesAreToldByHost() {
        #expect(Cloud.provider(of: "https://api.openai.com/v1") == "OpenAI")
        #expect(Cloud.provider(of: " https://api.groq.com/openai/v1 ") == "Groq")
        #expect(Cloud.provider(of: "https://api.deepseek.com/v1") == "DeepSeek")
        #expect(Cloud.provider(of: "https://api.eu.residency.elevenlabs.io/v1") == "ElevenLabs")
        #expect(Cloud.provider(of: "https://notopenai.com/v1") == nil)
        #expect(Cloud.provider(of: "not an address") == nil)
    }

    /// From the App Store in China mainland, services from elsewhere aren't used.
    @Test func servicesFromOutsideChinaMainland() {
        #expect(Cloud.isAbroad("https://api.openai.com/v1"))
        #expect(Cloud.isAbroad("https://api.elevenlabs.io/v1"))
        #expect(!Cloud.isAbroad("https://api.deepseek.com/v1"))
        #expect(!Cloud.isAbroad("https://api.siliconflow.cn/v1"))
        #expect(Cloud.isAbroad("https://api.siliconflow.com/v1"))
    }

    /// ElevenLabs typed as an address: its own endpoint on that host,
    /// whatever path was typed.
    @Test func elevenLabsEndpointOnATypedHost() {
        #expect(Cloud.elevenLabsEndpoint(URL(string: "https://api.eu.residency.elevenlabs.io/v1"))?.absoluteString
                == "https://api.eu.residency.elevenlabs.io/v1/speech-to-text")
        #expect(Cloud.elevenLabsEndpoint(URL(string: "https://api.elevenlabs.io"))?.absoluteString == Cloud.elevenLabsBase)
        #expect(Cloud.elevenLabsEndpoint(nil) == nil)
    }

    // MARK: Record only

    private func recording() -> LocalRecording {
        LocalRecording(id: "a", startedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func aRecordingTakesItsModeOnce() {
        var r = recording()
        r.settleMode(recordOnly: true)
        #expect(r.isRecordOnly)
        // Transcription turned on while it goes on: still audio only.
        r.settleMode(recordOnly: false)
        #expect(r.isRecordOnly)
    }

    /// The stop arrives first, the start never did: settled then, rather
    /// than left neither one thing nor the other.
    @Test func settledByWhateverComesFirst() {
        var r = recording()
        #expect(r.recordOnly == nil)
        r.settleMode(recordOnly: false)
        #expect(r.recordOnly == false)
    }

    /// One already under way, saved by a version that didn't say: its
    /// parts are transcribed as they would have been.
    @Test func oneAlreadyUnderWayIsLeftAlone() {
        var r = recording()
        r.segments[0] = LocalSegment(index: 0, offset: 0, duration: 60)
        r.settleMode(recordOnly: true)
        #expect(r.recordOnly == nil)
        #expect(!r.isRecordOnly)
    }

    // MARK: Pause & resume

    @Test func elapsedExcludesSingleAndMultiplePauses() {
        var r = recording()
        let start = r.startedAt
        #expect(r.elapsed(at: start.addingTimeInterval(30)) == 30)

        // Pause from t=30 to t=90 (60s paused)
        r.setPaused(true, at: start.addingTimeInterval(30))
        #expect(r.isPaused)
        #expect(r.elapsed(at: start.addingTimeInterval(60)) == 30)
        #expect(r.elapsed(at: start.addingTimeInterval(90)) == 30)

        // Resume at t=90, check at t=110 -> 30 + 20 = 50s
        r.setPaused(false, at: start.addingTimeInterval(90))
        #expect(!r.isPaused)
        #expect(r.pausedTotal == 60)
        #expect(r.elapsed(at: start.addingTimeInterval(110)) == 50)

        // Second pause from t=110 to t=140 (30s paused)
        r.setPaused(true, at: start.addingTimeInterval(110))
        #expect(r.elapsed(at: start.addingTimeInterval(135)) == 50)
        r.setPaused(false, at: start.addingTimeInterval(140))
        #expect(r.pausedTotal == 90)
        #expect(r.elapsed(at: start.addingTimeInterval(155)) == 65)
    }

    @Test func pauseStateSurvivesCodable() throws {
        var r = recording()
        let pauseTime = r.startedAt.addingTimeInterval(15)
        r.setPaused(true, at: pauseTime)
        let decoded = try JSONDecoder().decode(LocalRecording.self, from: JSONEncoder().encode(r))
        #expect(decoded.isPaused)
        #expect(decoded.pausedAt == pauseTime)
        #expect(decoded.elapsed(at: pauseTime.addingTimeInterval(45)) == 15)
    }

    @Test func liveActivityContentStatePausedDefaultsNilAndRoundTrips() throws {
        let active = RecordingActivity.ContentState()
        #expect(active.paused == nil)
        var paused = RecordingActivity.ContentState()
        paused.paused = true
        let decoded = try JSONDecoder().decode(RecordingActivity.ContentState.self, from: JSONEncoder().encode(paused))
        #expect(decoded.paused == true)
    }
}
