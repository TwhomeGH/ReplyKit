import Foundation

/// 共用 JSON 巢狀深度掃描。
///
/// Foundation 的 `JSONSerialization`／`JSONDecoder` 沒有公開的深度上限；
/// 深層陣列可能遞迴到 stack guard。這個工具只掃描 bytes，不建立物件，
/// 讓 Socket 與 MetricReports 在解析前決定是否安全。
enum JSONDepth {
    /// Socket 訊息允許的最大深度；正常訊息約 2–4 層。
    static let maxSocketDepth = 32

    /// MetricKit 報告允許解析的深度；超過時保留原文但不做摘要。
    static let maxReportDepth = 16

    /// 回傳 JSON 的最大巢狀深度；格式不完整、括號類型不匹配或字串未閉合時回傳 nil。
    ///
    /// 只追蹤字串外的 `{}`／`[]`；escape 與引號內的大括號不計入。
    static func maxDepth(_ data: Data) -> Int? {
        var stack: [UInt8] = []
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
                stack.append(byte)
                maximum = max(maximum, stack.count)
            case 0x7D: // }
                guard stack.popLast() == 0x7B else { return nil }
            case 0x5D: // ]
                guard stack.popLast() == 0x5B else { return nil }
            default:
                break
            }
        }
        guard !inString, stack.isEmpty else { return nil }
        return maximum
    }

    /// 在指定深度內才可安全交給 Foundation JSON 解析。
    ///
    /// `limit` 是包含的最大深度（inclusive）：深度等於 `limit` 仍安全。
    static func isSafe(_ data: Data, limit: Int = maxSocketDepth) -> Bool {
        guard let depth = maxDepth(data) else { return false }
        return depth <= limit
    }
}
