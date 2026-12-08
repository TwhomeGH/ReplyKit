import Foundation

/// 首幀設定完成前不交付影片；不保存影格，避免初始化等待變成延遲佇列。
final class ReplayVideoConfigurationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = UUID()
    private var configuring = false
    private var ready = false

    /// 新串流或尺寸變更會撤銷舊設定工作的完成資格。
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        generation = UUID()
        configuring = false
        ready = false
    }

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ready
    }

    /// 只有一個回呼能取得設定資格；其他影格直接略過，不建立等待 Task。
    func begin() -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard !ready, !configuring else { return nil }
        configuring = true
        return generation
    }

    /// 成功才開放交付；失敗保留關閉狀態，由呼叫端結束直播。
    func finish(_ token: UUID, succeeded: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard token == generation else { return }
        configuring = false
        ready = succeeded
    }
}
