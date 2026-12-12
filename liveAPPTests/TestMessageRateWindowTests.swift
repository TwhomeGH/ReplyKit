import Testing
@testable import liveAPP

struct TestMessageRateWindowTests {
    @Test func countsMessagesInsideSixtySecondWindow() {
        var window = TestMessageRateWindow()
        window.record(now: 100)
        window.record(now: 101)
        #expect(window.count(now: 101) == 2)

        window.record(now: 130)
        #expect(window.count(now: 130) == 3)
        #expect(window.count(now: 161) == 1)
        #expect(window.count(now: 191) == 0)
    }

    @Test func keepsHighVolumeCountsWithoutStoringEachTimestamp() {
        var window = TestMessageRateWindow()
        for _ in 0..<1_000 {
            window.record(now: 100)
        }
        #expect(window.count(now: 100) == 1_000)
    }
}
