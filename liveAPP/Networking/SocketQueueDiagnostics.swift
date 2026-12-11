import Foundation

/// SocketServer 序列 queue 的等待與工作耗時統計。
///
/// 這個型別只在 `SocketServer` 的專用 queue 上更新；它不用鎖保護，
/// 也不應直接從其他執行緒寫入。`maxEnqueueWaitSeconds` 只涵蓋單一
/// `sendTo` 路徑，這裡補上一般工作項目的耗時，用來定位誰占住 queue。
struct SocketQueueDiagnostics: Sendable, Equatable {
    /// 超過此值就視為一次慢操作；預設 200ms，足以區分一般排程延遲與卡住。
    static let slowWorkThreshold: TimeInterval = 0.2

    private(set) var maxWaitSeconds: TimeInterval = 0
    private(set) var maxWaitOperation = ""
    private(set) var maxWorkSeconds: TimeInterval = 0
    private(set) var maxWorkOperation = ""
    private(set) var slowWorkCount: UInt64 = 0
    private(set) var lastSlowWork = ""
    private(set) var lastSlowWorkSeconds: TimeInterval = 0

    /// 記錄工作從被排入 queue 到真正開始執行的等待時間。
    mutating func recordWait(operation: String, seconds: TimeInterval) {
        let value = max(0, seconds)
        guard value > maxWaitSeconds else { return }
        maxWaitSeconds = value
        maxWaitOperation = operation
    }

    /// 記錄工作本身占用 queue 的時間；回傳是否超過慢操作門檻。
    @discardableResult
    mutating func recordWork(operation: String, seconds: TimeInterval) -> Bool {
        let value = max(0, seconds)
        if value > maxWorkSeconds {
            maxWorkSeconds = value
            maxWorkOperation = operation
        }
        guard value >= Self.slowWorkThreshold else { return false }
        slowWorkCount &+= 1
        lastSlowWork = operation
        lastSlowWorkSeconds = value
        return true
    }

    /// 一行式健康摘要；保留空字串欄位，方便舊 log 解析器容忍缺少值。
    var summary: String {
        "queueMaxWait=\(String(format: "%.3f", maxWaitSeconds)) queueMaxWaitOp=\(maxWaitOperation) queueMaxWork=\(String(format: "%.3f", maxWorkSeconds)) queueMaxWorkOp=\(maxWorkOperation) queueSlowWork=\(slowWorkCount) queueLastSlow=\(lastSlowWork) queueLastSlowSeconds=\(String(format: "%.3f", lastSlowWorkSeconds))"
    }
}
