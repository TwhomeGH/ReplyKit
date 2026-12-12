import Foundation

/// 已通過入口驗證的廣告請求；空白文字不會建立這個型別。
struct AdOverlayRequest: Equatable, Sendable {
    let user: String
    let text: String
    let iconURL: String?
    let useTTS: Bool
    let isTest: Bool
    let receivedAt: TimeInterval
}

/// 廣告排隊決策；`.present` 表示目前沒有 active 廣告，可直接顯示。
enum AdOverlayAdmission: Equatable {
    case present(AdOverlayRequest)
    case queued
    case droppedEmpty
    case droppedQueueFull
}

/// 主 App 的 AdOverlay 有界佇列。
///
/// 規則刻意固定且可觀測：
/// - 空白文字直接丟棄，不建立 overlay 狀態。
/// - 目前有廣告時排隊，最多保留 2 筆。
/// - 佇列已滿時丟棄新進請求，不淘汰已接受的廣告。
/// - 排隊超過 10 秒即視為過期，下一個廣告開始前丟棄。
struct AdOverlayQueue {
    static let maxPending = 2
    static let maxAge: TimeInterval = 10

    private(set) var pending: [AdOverlayRequest] = []
    private(set) var received = 0
    private(set) var presented = 0
    private(set) var queued = 0
    private(set) var droppedEmpty = 0
    private(set) var droppedQueueFull = 0
    private(set) var droppedExpired = 0

    /// 入口 admission；`active` 為目前是否已有廣告顯示中。
    mutating func enqueue(
        user: String,
        text: String,
        iconURL: String?,
        useTTS: Bool,
        isTest: Bool = false,
        now: TimeInterval,
        active: Bool
    ) -> AdOverlayAdmission {
        received += 1
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            droppedEmpty += 1
            return .droppedEmpty
        }
        let request = AdOverlayRequest(
            user: user.isEmpty ? "贊助訊息" : user,
            text: trimmed,
            iconURL: iconURL,
            useTTS: useTTS,
            isTest: isTest,
            receivedAt: now)
        guard active else {
            presented += 1
            return .present(request)
        }
        guard pending.count < Self.maxPending else {
            droppedQueueFull += 1
            return .droppedQueueFull
        }
        pending.append(request)
        queued += 1
        return .queued
    }

    /// 取出下一筆；先移除已超過 TTL 的請求。回傳 nil 表示佇列已空。
    mutating func next(now: TimeInterval) -> AdOverlayRequest? {
        while let first = pending.first, now - first.receivedAt > Self.maxAge {
            pending.removeFirst()
            droppedExpired += 1
        }
        guard !pending.isEmpty else { return nil }
        presented += 1
        return pending.removeFirst()
    }

    /// 使用者明確關閉／停止 PiP 時清空待顯示廣告；累計統計保留。
    mutating func removeAll() {
        pending.removeAll()
    }

    var summary: String {
        "received=\(received) presented=\(presented) queued=\(queued) droppedEmpty=\(droppedEmpty) droppedQueueFull=\(droppedQueueFull) droppedExpired=\(droppedExpired) pending=\(pending.count) maxPending=\(Self.maxPending) maxAge=\(Self.maxAge)"
    }
}
