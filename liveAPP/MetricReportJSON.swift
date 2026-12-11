import Foundation

/// MetricKit 報告的 JSON 深度防護。
///
/// `JSONSerialization` 沒有深度上限；遇到巢狀過深的系統報告時，遞迴寫入
/// 可能直接撞到執行緒 stack guard。這裡只掃描 bytes，不建立 Foundation 物件，
/// 讓呼叫端在解析前先決定是否安全。
enum MetricReportJSON {
    /// 超過此深度就不做摘要／解析；仍可保留原始 JSON 供使用者查看。
    static let maxSafeDepth = 16

    /// 回傳 JSON 的最大巢狀深度；格式不完整或字串未閉合時回傳 nil。
    ///
    /// 只追蹤字串外的 `{}`／`[]`；escape 與引號內的大括號不計入。
    static func maxDepth(_ data: Data) -> Int? {
        var depth = 0
        var maximum = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // backslash
                    escaped = true
                } else if byte == 0x22 { // quote
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x22: // quote
                inString = true
            case 0x7B, 0x5B: // { [
                depth += 1
                maximum = max(maximum, depth)
            case 0x7D, 0x5D: // } ]
                depth -= 1
                guard depth >= 0 else { return nil }
            default:
                break
            }
        }
        guard !inString, depth == 0 else { return nil }
        return maximum
    }

    /// 在安全深度內解析報告，回傳時間範圍與摘要；超過深度時不解析。
    static func summary(_ data: Data) -> (begin: String, end: String, summary: String) {
        guard let depth = maxDepth(data), depth <= maxSafeDepth,
              let report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ("未知", "未知", "巢狀內容過深或無法解析，請查看原始 JSON。")
        }
        let begin = report["timeStampBegin"] as? String ?? "未知"
        let end = report["timeStampEnd"] as? String ?? "未知"
        return (begin, end, MetricReportEntry.summary(for: report))
    }
}
