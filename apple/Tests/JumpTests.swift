import Foundation
import Testing
@testable import Jotto

@Suite struct JumpTests {
    @Test func digitsComeInFromTheRight() {
        #expect(JumpTime.seconds("5") == 5)
        #expect(JumpTime.seconds("130") == 90)
        #expect(JumpTime.seconds("50000") == 18_000)
        #expect(JumpTime.seconds("94210") == 34_930)
        #expect(JumpTime.seconds("") == nil)
    }

    @Test func readsAsTyped() {
        #expect(JumpTime.shown("5") == "0:05")
        #expect(JumpTime.shown("90") == "0:90")
        #expect(JumpTime.seconds("90") == 90)
        #expect(JumpTime.shown("50000") == "5:00:00")
    }

    @Test func keepsOnlyDigits() {
        #expect(JumpTime.digits("5:00:00") == "50000")
        #expect(JumpTime.digits("0005") == "5")
        #expect(JumpTime.digits("1234567") == "234567")
        #expect(JumpTime.digits("٥٠٠") == "500")
        #expect(JumpTime.digits("abc") == "")
    }

    @Test func zeroIsTheStart() {
        #expect(JumpTime.digits("0") == "0")
        #expect(JumpTime.digits("000") == "0")
        #expect(JumpTime.digits("05") == "5")
        #expect(JumpTime.seconds("0") == 0)
        #expect(JumpTime.shown("0") == "0:00")
    }

    @Test func overviewTellsBusyFromQuiet() {
        // Quiet but for one loud knock, then talk, then silence.
        var levels = [Float](repeating: 0.1, count: 3_000)
        levels[100] = 1
        levels += [Float](repeating: 0.8, count: 3_000) + [Float](repeating: 0, count: 3_000)
        let bars = JumpTime.overview(levels, bars: 60)
        #expect(bars.count == 60)
        #expect(bars[0] < 0.2)
        #expect(bars[30] == 1)
        #expect(bars[50] == 0)
        #expect(JumpTime.overview([0.2, 0.4], bars: 64) == [0.2, 0.4])
        #expect(JumpTime.overview([], bars: 64).isEmpty)
    }
}
