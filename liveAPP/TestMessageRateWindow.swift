import Foundation

/// 以 5 秒為 bucket、保留最近 60 秒的測試訊息計數。
///
/// 壓力測試可能每秒送很多則訊息，因此不保存每一筆時間戳；
/// 只保留固定數量的 bucket，查詢與記錄都是 O(bucketCount)。
struct TestMessageRateWindow {
    static let bucketSeconds: TimeInterval = 5
    static let bucketCount = 12

    private var buckets = [UInt64](repeating: 0, count: TestMessageRateWindow.bucketCount)
    private var currentIndex = 0
    private var bucketStart: TimeInterval = 0
    private var initialized = false

    /// 記錄一則測試訊息。
    mutating func record(now: TimeInterval) {
        advance(to: now)
        buckets[currentIndex] &+= 1
    }

    /// 最近 60 秒的測試訊息數；沒有訊息時回傳 0。
    mutating func count(now: TimeInterval) -> UInt64 {
        advance(to: now)
        return buckets.reduce(0, +)
    }

    private mutating func advance(to now: TimeInterval) {
        guard initialized else {
            bucketStart = floor(now / Self.bucketSeconds) * Self.bucketSeconds
            initialized = true
            return
        }

        let elapsedBuckets = Int(floor((now - bucketStart) / Self.bucketSeconds))
        guard elapsedBuckets > 0 else { return }

        if elapsedBuckets >= Self.bucketCount {
            buckets = [UInt64](repeating: 0, count: Self.bucketCount)
            currentIndex = 0
            bucketStart += TimeInterval(elapsedBuckets) * Self.bucketSeconds
            return
        }

        for _ in 0..<elapsedBuckets {
            currentIndex = (currentIndex + 1) % Self.bucketCount
            buckets[currentIndex] = 0
        }
        bucketStart += TimeInterval(elapsedBuckets) * Self.bucketSeconds
    }
}
