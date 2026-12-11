import Testing
@testable import liveAPP

struct SocketQueueDiagnosticsTests {
    @Test func keepsLargestWaitAndWork() {
        var diagnostics = SocketQueueDiagnostics()
        diagnostics.recordWait(operation: "enqueue", seconds: 0.1)
        diagnostics.recordWait(operation: "receive", seconds: 0.4)
        diagnostics.recordWork(operation: "handle:heartbeat", seconds: 0.05)
        diagnostics.recordWork(operation: "sendNextPayload", seconds: 0.35)

        #expect(diagnostics.maxWaitSeconds == 0.4)
        #expect(diagnostics.maxWaitOperation == "receive")
        #expect(diagnostics.maxWorkSeconds == 0.35)
        #expect(diagnostics.maxWorkOperation == "sendNextPayload")
    }

    @Test func countsOnlyWorkAtOrAboveThreshold() {
        var diagnostics = SocketQueueDiagnostics()
        let fast = diagnostics.recordWork(
            operation: "fast", seconds: SocketQueueDiagnostics.slowWorkThreshold - 0.01)
        #expect(!fast)
        #expect(diagnostics.slowWorkCount == 0)

        let slow = diagnostics.recordWork(
            operation: "slow", seconds: SocketQueueDiagnostics.slowWorkThreshold)
        #expect(slow)
        #expect(diagnostics.slowWorkCount == 1)
        #expect(diagnostics.lastSlowWork == "slow")
        #expect(diagnostics.lastSlowWorkSeconds == SocketQueueDiagnostics.slowWorkThreshold)
    }

    @Test func clampsNegativeMeasurements() {
        var diagnostics = SocketQueueDiagnostics()
        diagnostics.recordWait(operation: "negative", seconds: -1)
        diagnostics.recordWork(operation: "negative", seconds: -1)
        #expect(diagnostics.maxWaitSeconds == 0)
        #expect(diagnostics.maxWorkSeconds == 0)
        #expect(diagnostics.slowWorkCount == 0)
    }

    @Test func summaryIncludesOperationAndSlowCount() {
        var diagnostics = SocketQueueDiagnostics()
        diagnostics.recordWait(operation: "receive", seconds: 1.25)
        diagnostics.recordWork(operation: "handle:StreamMessage", seconds: 0.4)
        let summary = diagnostics.summary
        #expect(summary.contains("queueMaxWait=1.250"))
        #expect(summary.contains("queueMaxWaitOp=receive"))
        #expect(summary.contains("queueMaxWorkOp=handle:StreamMessage"))
        #expect(summary.contains("queueSlowWork=1"))
    }
}
