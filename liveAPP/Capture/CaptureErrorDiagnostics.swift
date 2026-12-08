import Foundation

/// 只輸出已知錯誤欄位；不傾印 userInfo 或 RTMP arguments。
enum CaptureErrorDiagnostics {
    static func endpoint(_ raw: String, key: String) -> String {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              ["rtmp", "rtmps"].contains(scheme), let host = url.host, !host.isEmpty else {
            return "endpoint=invalid expected=rtmp://host[:port]/app"
        }
        let port = url.port ?? (scheme == "rtmps" ? 443 : 1935)
        let path = sanitize(url.path, secrets: [key])
        return "scheme=\(scheme) host=\(sanitize(host, secrets: [key])) port=\(port) portSource=\(url.port == nil ? "default" : "explicit") appPath=\(path)"
    }
    static func sanitize(_ text: String, secrets: [String]) -> String {
        StreamLogPolicy.sanitize(text, secrets: secrets)
    }

    static func describe(_ error: Error, secrets: [String]) -> String {
        var parts = ["type=\(String(reflecting: type(of: error)))"]
        if Mirror(reflecting: error).displayStyle == .enum {
            parts.append("detail=\(String(describing: error))")
        }
        var current: NSError? = error as NSError
        var seen = Set<ObjectIdentifier>()
        for depth in 0..<4 {
            guard let item = current, seen.insert(ObjectIdentifier(item)).inserted else { break }
            parts.append("cause[\(depth)] domain=\(item.domain) code=\(item.code) description=\(item.localizedDescription)")
            if let reason = item.localizedFailureReason { parts.append("reason=\(reason)") }
            if let recovery = item.localizedRecoverySuggestion { parts.append("recovery=\(recovery)") }
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return sanitize(parts.joined(separator: " | "), secrets: secrets)
    }
}
