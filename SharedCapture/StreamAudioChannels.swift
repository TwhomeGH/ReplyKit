import Foundation

/// Mixer 輸出聲道數的主設定。
///
/// 這是輸出格式政策，不是來源軌屬性：即使只有 mic 單軌，也應依此值輸出
/// mono 或 stereo；不應再由 App 軌是否存在推導。
enum StreamAudioChannels: String, CaseIterable, Identifiable, Sendable {
    case mono = "1"
    case stereo = "2"

    static let storageKey = "streamAudioChannels"

    /// 沒有設定或儲存值無效時預設 stereo。
    static let defaultChannels: UInt32 = 2

    var id: String { rawValue }

    /// 寫入 `AudioMixerSettings.channels` 的聲道數。
    var channels: UInt32 {
        self == .mono ? 1 : 2
    }

    var titleKey: String { "audio.channels." + rawValue }

    static func load(from defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: storageKey) ?? "") ?? .stereo
    }
}
