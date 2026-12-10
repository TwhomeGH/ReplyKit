import Foundation

/// 兩種擷取來源共用的 Mixer 輸出取樣率；實際重取樣由 HaishinKit 的
/// `AudioMixerSettings.sampleRate` 與 AVAudioConverter 執行。
enum StreamAudioSampleRate: String, CaseIterable, Identifiable, Sendable {
    case hz44100 = "44100"
    case hz48000 = "48000"

    static let storageKey = "streamAudioSampleRate"

    /// 沒有設定或儲存值無效時固定 48 kHz，避免 ReplayKit 的 44.1k App 軌
    /// 讓輸出格式隨來源漂移。
    static let defaultRate: Float64 = 48_000

    var id: String { rawValue }
    var sampleRate: Float64 { rawValue == Self.hz44100.rawValue ? 44_100 : 48_000 }
    var titleKey: String { "audio.sampleRate." + rawValue }

    static func load(from defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: storageKey) ?? "") ?? .hz48000
    }
}
