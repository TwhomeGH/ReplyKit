import Foundation
import HaishinKit
import RTMPHaishinKit

/// App 與擴展共用的篩選契約；文字分類只作舊版底層相容，不影響 telemetry。
enum StreamLogPolicy {
    static func transport(_ level: RTMPLogLevel, always: Bool, detailed: Bool,
                          message: String = "") -> Bool {
        guard always || level == .warn || level == .error || (detailed && level != .trace) else {
            return false
        }
        if !always, isRepeatedTransportNoise(message) { return false }
        return true
    }

    /// 每秒 pending frames 與每個 sequence header 對診斷附表價值低，會淹沒其他傳輸事件。
    static func isRepeatedTransportNoise(_ message: String) -> Bool {
        message.contains("[60FPS Debug] pending frames")
            || message.contains("video sequence header queued")
    }

    /// 底層尚未提供結構化分類；新增摘要只在此維護，不散落於擷取來源。
    static func core(_ message: String) -> Bool {
        ["[ContentSyncAudit]", "[AudioWorkAudit]"].contains { message.hasPrefix($0) }
    }

    /// 共用遮蔽：已知串流秘密、URL 與常見憑證欄位；限制單筆輸出大小。
    static func sanitize(_ text: String, secrets: [String] = []) -> String {
        var result = text
        var tokens = secrets
        for secret in secrets {
            tokens.append(secret.removingPercentEncoding ?? secret)
            if let components = URLComponents(string: secret) {
                tokens += [components.user, components.password].compactMap { $0 }
                tokens += (components.queryItems ?? []).compactMap(\.value)
            }
            if let base = secret.split(separator: "?").first { tokens.append(String(base)) }
        }
        for token in Set(tokens).filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
            result = result.replacingOccurrences(of: token, with: "<redacted>")
        }
        result = result.replacingOccurrences(of: #"(?i)\b(?:rtmps?|https?)://[^\s\"<>]+"#, with: "<url>", options: .regularExpression)
        result = result.replacingOccurrences(of: #"(?i)(token|password|secret|key|signature|auth)\s*[=:]\s*[^\s,;]+"#, with: "$1=<redacted>", options: .regularExpression)
        return String(result.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ").prefix(4096))
    }
}

/// 每程序共用一個接收器；App 與擴展是不同程序，分別持有自己的安裝 token。
/// handler 只做篩選並送入有界佇列，檔案／Socket I/O 在背景 drain 執行。
final class StreamLogReceiver: @unchecked Sendable {
    static let shared = StreamLogReceiver()
    private static let coreToken = HaishinKit.logger.installLogHandler { _, message in
        guard StreamLogPolicy.core(message) else { return }
        shared.enqueue(title: "HaishinKit", message: StreamLogPolicy.sanitize(message))
    }
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.stream.diagnostic.logs", qos: .utility)
    private var pending: [(String, String)] = []
    private var draining = false
    private var dropped: UInt64 = 0
    private var lastDropReport = -Double.infinity

    private init() {}

    /// token 保留至程序結束，避免每次開播重複註冊；停止推流不移除共用接收器。
    static func install() { _ = coreToken }

    /// 呼叫端先依共用政策篩選，並在入列前遮蔽 session 的秘密。
    func enqueue(title: String, message: String) {
        lock.lock()
        guard pending.count < 128 else {
            dropped &+= 1
            lock.unlock()
            return
        }
        pending.append((String(title.prefix(128)), String(message.prefix(4096))))
        let start = !draining
        draining = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    /// 單一消費者；溢出只丟日誌，明示次數且不影響媒體或 telemetry。
    private func drain() {
        while true {
            lock.lock()
            let now = ProcessInfo.processInfo.systemUptime
            let reportDrops = dropped > 0 && now - lastDropReport >= 30
            let lost = reportDrops ? dropped : 0
            if reportDrops { dropped = 0; lastDropReport = now }
            let item = pending.isEmpty ? nil : pending.removeFirst()
            if item == nil { draining = false }
            lock.unlock()
            if lost > 0 { sendlog(message: "[StreamLogReceiver] dropped=\(lost) reason=queueLimit") }
            guard let item else { return }
            sendlog(title: item.0, message: item.1)
        }
    }
}
