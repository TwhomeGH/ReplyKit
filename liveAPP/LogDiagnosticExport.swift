import Foundation
import SwiftUI

/// 分塊篩選固定快照；不修改主日誌，不把整個檔案載入記憶體。
enum LogDiagnosticExport {
    /// 解析既有中文時間戳；其他格式交由目前語系及英文短日期解析。
    static func date(in line: String, zone: TimeZone) -> Date? {
        let pattern = #"^(\d{4})/(\d{1,2})/(\d{1,2})\s*(凌晨|清晨|早上|上午|中午|下午|晚上)?\s*(\d{1,2}):(\d{2}):(\d{2})"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
            func part(_ n: Int) -> String {
                guard let range = Range(match.range(at: n), in: line) else { return "" }
                return String(line[range])
            }
            var hour = Int(part(5)) ?? 0
            let period = part(4)
            if !period.isEmpty {
                hour %= 12
                if ["中午", "下午", "晚上"].contains(period) { hour += 12 }
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            return calendar.date(from: DateComponents(year: Int(part(1)), month: Int(part(2)),
                day: Int(part(3)), hour: hour, minute: Int(part(6)), second: Int(part(7))))
        }
        guard let separator = line.range(of: ": ") else { return nil }
        let prefix = String(line[..<separator.lowerBound])
        for locale in [Locale.current, Locale(identifier: "en_US")] {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = zone
            formatter.dateStyle = .short
            formatter.timeStyle = .medium
            if let date = formatter.date(from: prefix) { return date }
        }
        return nil
    }

    /// 遮蔽 RTMP URL 與常見具名憑證；不宣稱能識別任意聊天文字中的秘密。
    static func redacted(_ line: String) -> String {
        var value = line
        for pattern in [#"(?i)rtmps?://[^\s\"<>]+"#,
                        #"(?i)(?:password|passwd|token|streamkey|stream_key|authorization|密碼|金鑰)\s*[=:：]\s*(?:\"[^\"]*\"|[^\s,;]+)"#] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                value = regex.stringByReplacingMatches(in: value,
                    range: NSRange(value.startIndex..., in: value), withTemplate: "[已遮蔽]")
            }
        }
        return value
    }

    /// 只讀 snapshot；續行跟隨最近一筆時間戳。輸出不含範圍外事件。
    /// - Returns: 可分享的 UTF-8 檔；時間區間包含起點與終點。
    static func extract(snapshot: URL, start: Date, end: Date, zone: TimeZone) throws -> URL {
        let nameFormatter = DateFormatter()
        nameFormatter.locale = Locale(identifier: "en_US_POSIX")
        nameFormatter.timeZone = zone
        nameFormatter.dateFormat = "yyyyMMdd-HHmm"
        let name = "diagnostic-\(nameFormatter.string(from: start))-\(nameFormatter.string(from: end)).txt"
        let output = snapshot.deletingLastPathComponent().appendingPathComponent(name)
        let input = try FileHandle(forReadingFrom: snapshot)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        func write(_ text: String) throws { try writer.write(contentsOf: Data(text.utf8)) }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = zone
        try write("診斷日誌\n範圍：\(formatter.string(from: start)) ～ \(formatter.string(from: end))\n時區：\(zone.identifier)（原日誌未保存時區，依此解讀）\n僅包含快照當時已寫入的日誌；已遮蔽常見憑證，分享前請檢視。\n\n")
        var pending = Data()
        var selected = false
        var lines = 0
        var undated = 0
        var archives = 0
        var gaps = 0
        var maxGap: TimeInterval = 0
        var firstSelected: Date?
        var lastSelected: Date?
        var lastSelectedTimestamp: Date?
        let gapThreshold: TimeInterval = 60
        func consume(_ data: Data) throws {
            let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            if line.hasPrefix("[ArchiveBoundary]") {
                archives += 1
                selected = false
                return
            }
            if line.hasPrefix("[Retention]") { try write(line + "\n"); return }
            if let timestamp = date(in: line, zone: zone) {
                selected = timestamp >= start && timestamp <= end
                if selected, let previous = lastSelectedTimestamp {
                    let interval = timestamp.timeIntervalSince(previous)
                    if interval >= gapThreshold {
                        gaps += 1
                        maxGap = max(maxGap, interval)
                        try write("[CoverageGap] previous=\(formatter.string(from: previous)) next=\(formatter.string(from: timestamp)) seconds=\(String(format: "%.1f", interval)) kind=noRecords\n")
                    }
                }
                if selected {
                    if firstSelected == nil { firstSelected = timestamp }
                    lastSelected = timestamp
                    lastSelectedTimestamp = timestamp
                }
            } else if line.first?.isNumber == true && line.contains(":") {
                selected = false
                undated += 1
            }
            if selected { try write(redacted(line) + "\n"); lines += 1 }
        }
        while let chunk = try input.read(upToCount: 65536), !chunk.isEmpty {
            try Task.checkCancellation()
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 10) {
                try consume(Data(pending[..<newline]))
                pending.removeSubrange(...newline)
            }
            guard pending.count <= 8 * 1024 * 1024 else {
                throw NSError(domain: "LogExport", code: 2, userInfo: [NSLocalizedDescriptionKey: "單行超過 8 MiB，匯出已停止，請使用完整日誌。"])
            }
        }
        if !pending.isEmpty { try consume(pending) }
        let firstText = firstSelected.map { formatter.string(from: $0) } ?? "none"
        let lastText = lastSelected.map { formatter.string(from: $0) } ?? "none"
        try write("\n[Coverage] archives=\(archives) first=\(firstText) last=\(lastText) gapsOver60s=\(gaps) maxGapSeconds=\(String(format: "%.1f", maxGap)) note=noRecordsMayBeIdleOrBackground\n")
        try write("[匯出摘要] 選取 \(lines) 行；疑似日期但無法解析 \(undated) 行。無日期續行依前一筆時間歸屬。\n")
        try writer.synchronize()
        return output
    }
}

/// 範圍匯出與分享入口；檔案置於快取，不改動 log.txt。
struct LogDiagnosticExportView: View {
    @State private var mode = 3
    @State private var start = Calendar.current.startOfDay(for: Date())
    @State private var end = Date()
    @State private var busy = false
    @State private var result: URL?
    @State private var error: String?
    @State private var work: Task<Void, Never>?

    var body: some View {
        Form {
            Section("匯出範圍") {
                Picker("時間", selection: $mode) {
                    Text("本次啟動到現在").tag(3)
                    Text("上次前景到背景").tag(4)
                    Text("本次前景到現在").tag(5)
                    Text("上次前景到現在").tag(6)
                    Text("推流中：本次推流到現在").tag(7)
                    Text("上次推流：起點到現在").tag(8)
                    Text("上次推流期間").tag(9)
                    Text("最近一小時").tag(1)
                    Text("今天").tag(0)
                    Text("自訂範圍").tag(2)
                }
                if mode == 2 {
                    DatePicker("開始", selection: $start)
                    DatePicker("結束", selection: $end)
                }
                if mode == 3 {
                    Text("本次啟動：" + AppSession.launchDate.formatted(date: .abbreviated, time: .standard))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if mode == 4 {
                    if let interval = AppSession.lastForegroundInterval {
                        Text("上次前景 active → 背景：" + interval.start.formatted(date: .abbreviated, time: .standard)
                            + " ～ " + interval.end.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("尚無上次前景到背景區間。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                if mode == 5 {
                    if let start = AppSession.currentForegroundStartedAt {
                        Text("本次前景 active 起點：" + start.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("目前不在前景 active；請回到 App 後再選此範圍。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                if mode == 6 {
                    if let start = AppSession.lastForegroundInterval?.start {
                        Text("上次前景 active 起點：" + start.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("尚無上次前景 active 區間。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                if mode == 7 {
                    if let start = AppSession.currentStreamStartedAt {
                        Text("目前推流中，起點：" + start.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("只在推流進行中可用；停止後請改用「上次推流」範圍。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("目前沒有進行中的推流；請改用上次推流或自訂範圍。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                if mode == 8 {
                    if let interval = AppSession.lastStreamInterval {
                        Text("上次推流起點：" + interval.start.formatted(date: .abbreviated, time: .standard)
                            + "；停播於 " + interval.end.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("包含停播後到按下產生時的紀錄；只看推流期間請選「上次推流期間」。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("尚無已完成的推流區間。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                if mode == 9 {
                    if let interval = AppSession.lastStreamInterval {
                        Text("上次推流期間：" + interval.start.formatted(date: .abbreviated, time: .standard)
                            + " ～ " + interval.end.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("尚無已完成的推流區間。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Text("時區：" + TimeZone.current.identifier)
                Text("保留範圍內所有紀錄及多行續文。本次啟動以 App 啟動標記為起點；上次前景到背景以前景 active 起點到進背景為止；本次／上次前景到現在以前景 active 起點到按下產生時；推流中：本次推流到現在只在推流進行中可用；上次推流：起點到現在包含停播後；上次推流期間只到停播為止。今天與最近一小時以按下產生時為準。原始日誌不變；背景或閒置期間沒有日誌時，匯出檔會標示 CoverageGap，不代表記錄被丟棄。")
                    .font(.caption)
            }.disabled(busy)
            Section {
                Button("產生診斷檔") { export() }
                    .disabled(busy || (mode == 2 && start > end)
                        || (mode == 4 && AppSession.lastForegroundInterval == nil)
                        || (mode == 5 && AppSession.currentForegroundStartedAt == nil)
                        || (mode == 6 && AppSession.lastForegroundInterval == nil)
                        || (mode == 7 && AppSession.currentStreamStartedAt == nil)
                        || (mode == 8 && AppSession.lastStreamInterval == nil)
                        || (mode == 9 && AppSession.lastStreamInterval == nil))
                if busy { ProgressView("正在篩選日誌…"); Button("取消") { work?.cancel() } }
                if let error { Text(error).foregroundStyle(.red) }
                if let result {
                    ShareLink(item: result) { Label("分享診斷檔", systemImage: "square.and.arrow.up") }
                }
                Text("包含常見敏感欄位遮蔽，但無法保證辨識任意文字中的秘密，分享前請檢視。匯出快取保留 7 天；包含主檔與可用封存；封存上限 7 天／256 MiB，超限清理會附缺口提示。")
                    .font(.caption)
            }
        }
        .navigationTitle("匯出診斷日誌")
        .onDisappear { work?.cancel() }
    }

    /// 固定時間範圍與時區，再背景處理快照；取消後不發布結果。
    private func export() {
        let now = Date(), zone = TimeZone.current
        let lastForeground = AppSession.lastForegroundInterval
        let lastStream = AppSession.lastStreamInterval
        let upper = mode == 2 ? end : (mode == 4
            ? (lastForeground?.end.addingTimeInterval(1) ?? now)
            : (mode == 9 ? (lastStream?.end.addingTimeInterval(1) ?? now) : now))
        let lower: Date
        switch mode {
        case 0:
            lower = Calendar.current.startOfDay(for: now)
        case 1:
            lower = now.addingTimeInterval(-3600)
        case 3:
            // 日誌時間只有秒精度；往前 1 秒確保啟動標記本身也被選入。
            lower = AppSession.launchDate.addingTimeInterval(-1)
        case 4:
            // 日誌時間只有秒精度；前後各留 1 秒，讓 active／background 邊界紀錄也被選入。
            lower = (lastForeground?.start ?? AppSession.launchDate).addingTimeInterval(-1)
        case 5:
            lower = (AppSession.currentForegroundStartedAt ?? AppSession.launchDate).addingTimeInterval(-1)
        case 6:
            // 上次前景起點到現在，保留中間背景期間的空白與恢復紀錄。
            lower = (lastForeground?.start ?? AppSession.launchDate).addingTimeInterval(-1)
        case 7:
            lower = (AppSession.currentStreamStartedAt ?? AppSession.launchDate).addingTimeInterval(-1)
        case 8:
            // 上次推流起點到現在，而不是只到停播；用來追停播後仍出現的收尾事件。
            lower = (lastStream?.start ?? AppSession.launchDate).addingTimeInterval(-1)
        case 9:
            // 只看上次推流的起點到停播，不含停播後的閒置。
            lower = (lastStream?.start ?? AppSession.launchDate).addingTimeInterval(-1)
        default:
            lower = start
        }
        busy = true; result = nil; error = nil
        work = Task {
            defer { busy = false }
            do {
                let snapshot = try await AppLogPersister.shared.diagnosticSnapshot(start: lower, end: upper)
                let job = Task.detached(priority: .utility) {
                    // 快照可能含未遮蔽憑證，工作結束即清理，原始 log.txt 不受影響。
                    defer {
                        do { try FileManager.default.removeItem(at: snapshot) }
                        catch { NSLog("Diagnostic snapshot cleanup failed: %@", error.localizedDescription) }
                    }
                    return try LogDiagnosticExport.extract(snapshot: snapshot, start: lower, end: upper, zone: zone)
                }
                let url = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                try Task.checkCancellation()
                result = url
            } catch is CancellationError { error = "已取消。" }
            catch { self.error = error.localizedDescription }
        }
    }
}
