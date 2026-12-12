import Testing
@testable import liveAPP

struct SocketServerHealthTests {
    @Test func summaryIncludesTestMessageCounters() {
        var health = SocketServerHealth()
        health.testMessages = 3
        health.testMessagesLastMinute = 2
        health.lastTestMessageAgeSeconds = 1.5
        #expect(health.logSummary.contains("testMessages=3"))
        #expect(health.logSummary.contains("testMessagesLastMinute=2"))
        #expect(health.logSummary.contains("lastTestMessageAgeSeconds=1.5"))
    }
}
