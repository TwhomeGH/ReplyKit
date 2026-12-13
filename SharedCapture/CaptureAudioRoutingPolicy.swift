/// 混音時鐘與輸出格式的共用政策。
///
/// `mainTrack` 決定 HaishinKit 以哪一軌推進混音時鐘；`outputFormatTrack`
/// 固定取 App 軌，避免切換時鐘時把立體聲輸出變成單聲道。
enum CaptureAudioRoutingPolicy {
    enum ClockPreference: String, Sendable {
        /// mic 存在時以 mic 當時鐘；mic 不在時由 App 軌接手。
        case microphoneWhenAvailable

        /// 一律以 App 軌當時鐘，即使 mic 同時存在。
        case appTrack
    }

    /// 套用政策後要寫回 `AudioMixerSettings` 的決策。
    struct Decision: Equatable, Sendable {
        /// 時鐘軌索引；`0` 為 App，`1` 為 mic。
        let mainTrack: UInt8

        /// 輸出格式軌索引，固定為 App 軌。
        let outputFormatTrack: UInt8

        /// 是否建立 mic 軌。
        let includesMicrophoneTrack: Bool
    }

    /// 依 mic 是否存在與時鐘偏好決定混音路由。
    ///
    /// - Parameters:
    ///   - microphone: 是否建立 mic 軌。
    ///   - preference: 時鐘偏好。
    ///   - microphoneVolume: mic 的即時音量；0 時即使麥克風存在，也不應由 mic 主導時鐘。
    /// - Returns: 要套用到 `AudioMixerSettings` 的混音決策。
    static func resolve(microphone: Bool,
                        preference: ClockPreference,
                        microphoneVolume: Float = 1) -> Decision {
        let mainTrack: UInt8
        switch preference {
        case .microphoneWhenAvailable:
            mainTrack = microphone && microphoneVolume > 0 ? 1 : 0
        case .appTrack:
            mainTrack = 0
        }

        return Decision(mainTrack: mainTrack,
                        outputFormatTrack: 0,
                        includesMicrophoneTrack: microphone)
    }
}
