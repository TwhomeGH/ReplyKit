import Testing
@testable import liveAPP

struct AdOverlayQueueTests {
    @Test func emptyTextIsDroppedBeforePresentation() {
        var queue = AdOverlayQueue()
        let result = queue.enqueue(
            user: "贊助訊息", text: "   \n", iconURL: nil, useTTS: false,
            now: 10, active: false)
        #expect(result == .droppedEmpty)
        #expect(queue.presented == 0)
        #expect(queue.droppedEmpty == 1)
        #expect(queue.pending.isEmpty)
    }

    @Test func inactiveAdPresentsImmediately() {
        var queue = AdOverlayQueue()
        let result = queue.enqueue(
            user: "u", text: "第一則", iconURL: nil, useTTS: false,
            now: 10, active: false)
        guard case .present(let request) = result else {
            Issue.record("預期直接顯示")
            return
        }
        #expect(request.text == "第一則")
        #expect(queue.presented == 1)
        #expect(queue.pending.isEmpty)
    }

    @Test func activeAdQueuesInOrderAndCapsAtTwo() {
        var queue = AdOverlayQueue()
        #expect(queue.enqueue(user: "u", text: "一", iconURL: nil, useTTS: false,
                              now: 10, active: true) == .queued)
        #expect(queue.enqueue(user: "u", text: "二", iconURL: nil, useTTS: false,
                              now: 11, active: true) == .queued)
        #expect(queue.enqueue(user: "u", text: "三", iconURL: nil, useTTS: false,
                              now: 12, active: true) == .droppedQueueFull)
        #expect(queue.pending.count == 2)
        #expect(queue.pending.map(\.text) == ["一", "二"])
        #expect(queue.droppedQueueFull == 1)
    }

    @Test func nextReturnsFIFOAndExpiresOldEntries() {
        var queue = AdOverlayQueue()
        _ = queue.enqueue(user: "u", text: "舊", iconURL: nil, useTTS: false,
                          now: 10, active: true)
        _ = queue.enqueue(user: "u", text: "新", iconURL: nil, useTTS: false,
                          now: 12, active: true)
        let next = queue.next(now: 12 + AdOverlayQueue.maxAge)
        #expect(next?.text == "新")
        #expect(queue.droppedExpired == 1)
        #expect(queue.presented == 1)
    }

    @Test func testAdKeepsTestFlagThroughQueue() {
        var queue = AdOverlayQueue()
        let result = queue.enqueue(
            user: "u", text: "測試廣告", iconURL: nil, useTTS: false, isTest: true,
            now: 10, active: false)
        guard case .present(let request) = result else {
            Issue.record("預期直接顯示")
            return
        }
        #expect(request.isTest)
    }

    @Test func removeAllClearsPendingButKeepsCounters() {
        var queue = AdOverlayQueue()
        _ = queue.enqueue(user: "u", text: "一", iconURL: nil, useTTS: false,
                          now: 10, active: true)
        _ = queue.enqueue(user: "u", text: "二", iconURL: nil, useTTS: false,
                          now: 11, active: true)
        queue.removeAll()
        #expect(queue.pending.isEmpty)
        #expect(queue.queued == 2)
        #expect(queue.summary.contains("pending=0"))
    }
}
