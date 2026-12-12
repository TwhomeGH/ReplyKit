import Foundation

/// 決定是否把一則訊息送到系統通知。
///
/// 測試訊息（`isTest`）一律不送系統通知，避免壓力測試或合成資料
/// 污染通知中心；一般訊息仍由使用者的通知開關決定。
enum SystemNotificationPolicy {
    /// 是否應該送出系統通知。
    /// - Parameters:
    ///   - isNotifyEnabled: 使用者是否開啟通知。
    ///   - isTest: 訊息是否為測試資料。
    /// - Returns: 只有使用者開啟且不是測試資料時才回傳 `true`。
    static func shouldPost(isNotifyEnabled: Bool, isTest: Bool) -> Bool {
        isNotifyEnabled && !isTest
    }
}
