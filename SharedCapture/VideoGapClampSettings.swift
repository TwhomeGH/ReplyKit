import Foundation

/// 直播影片長 gap 的處理設定。
///
/// 開啟時把超過上限的 video gap 壓成上一個正常 delta，避免播放器停在空洞；
/// 關閉時保留來源 gap，供 A/B 驗證 A/V wire 偏移。
enum VideoGapClampSettings {
    static let storageKey = "EnableVideoGapClamp"
    static let limitedSeconds: TimeInterval = 2.0

    /// 回傳 RTMPTimestamp 的 video gap 上限；nil 代表不壓縮。
    static func limit(from defaults: UserDefaults?) -> TimeInterval? {
        let enabled = defaults?.object(forKey: storageKey) as? Bool ?? true
        return enabled ? limitedSeconds : nil
    }
}
