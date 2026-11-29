import Foundation

/// 一場錄影的顯示模型；合併產物不重複計入來源時長與容量。
struct RecordingGroup: Identifiable {
    let id: UUID
    let items: [LocalRecording]
    var segments: [LocalRecording] { items.filter { $0.segmentGroup == id } }
    /// 同一群組已完成的合併產物；用來避免重複合併並在列表標示。
    var merged: LocalRecording? {
        items.first { $0.mergedFromGroup == id && $0.phase == .ready }
    }
    /// 影片樣本少了明顯一段的片段；不讓自動合併把凍結影片包成正常成品。
    var qualityIssues: [LocalRecording] {
        segments.filter { $0.qualityIssue != nil }
    }
    var hasQualityIssue: Bool { !qualityIssues.isEmpty }
    var isSegmented: Bool { !segments.isEmpty }
    var segmentCount: Int { segments.count }
    var created: Date { items.map(\.created).min() ?? .distantPast }
    var duration: Double { segments.reduce(0) { $0 + $1.duration } }
    var bytes: Int64 { segments.reduce(0) { $0 + $1.bytes } }
    /// 單段完成與缺段分開提示，避免把不需合併誤認為錄影失敗。
    var statusText: String {
        if hasQualityIssue { return "片段有影片缺口，已停止自動合併" }
        if merged != nil { return "已合併，原片段保留" }
        if canMerge { return "片段已完成，可展開播放或合併" }
        if segments.count == 1, segments.first?.phase == .ready, segments.first?.segmentNumber == 1 {
            return "單段錄影已完成，無需合併"
        }
        return "包含尚未完成或缺失片段，請展開檢查"
    }
    /// 至少兩個完成片段、序號從 1 連續，且沒有已知影片缺口，才可合併。
    /// 有缺口的片段直接合併會把凍結區段包成正常成品，因此連手動合併也不放行。
    var canMerge: Bool {
        segments.count >= 2 && !hasQualityIssue &&
        segments.allSatisfy { $0.phase == .ready } &&
        segments.compactMap(\.segmentNumber).sorted() == Array(1...segments.count)
    }

    /// 將來源片段與其合併產物歸入同組，其餘檔案獨立顯示。
    /// - Parameter recordings: 錄製庫目前的完整紀錄。
    /// - Returns: 依場次開始時間由新到舊排列的群組。
    static func make(_ recordings: [LocalRecording]) -> [RecordingGroup] {
        Dictionary(grouping: recordings, by: { $0.segmentGroup ?? $0.mergedFromGroup ?? $0.id })
            .map { key, values in
                RecordingGroup(id: key, items: values.sorted {
                    ($0.segmentNumber ?? Int.max) < ($1.segmentNumber ?? Int.max)
                })
            }
            .sorted { $0.created > $1.created }
    }
}
