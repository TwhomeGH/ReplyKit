/// 主 App UI、Socket 設定與 ReplyKit 共用的預設影片碼率。
///
/// 缺少 `bitRate` 偏好時必須回傳同一個值；主頁顯示 6000 kbps 時，
/// extension 不能偷偷 fallback 成 3900 或 4500 kbps。
enum StreamBitrateDefaults {
    static let defaultVideoBitrate = 6_000_000
}
