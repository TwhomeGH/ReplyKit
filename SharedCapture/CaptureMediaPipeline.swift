import HaishinKit

/// 兩種擷取來源共用 Mixer 建立與音訊軌道慣例。影音來源的轉換留在各自轉接層。
final class CaptureMediaPipeline: Sendable {
    let mixer = MediaMixer(captureSessionMode: .manual, multiTrackAudioMixingEnabled: true)

    static func audioSettings(
        from original: AudioMixerSettings,
        microphone: Bool,
        preference: CaptureAudioRoutingPolicy.ClockPreference = .microphoneWhenAvailable
    ) -> AudioMixerSettings {
        var settings = original
        settings.tracks[0] = .default
        if microphone { settings.tracks[1] = .default }
        else { settings.tracks.removeValue(forKey: 1) }

        // 混音時鐘由共用政策決定；輸出格式固定取自 App 軌，保留立體聲。
        // 時鐘軌中途停止時，HaishinKit 的 activeClockTrack 會接手。
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: microphone,
            preference: preference)
        settings.mainTrack = decision.mainTrack
        settings.outputFormatTrack = decision.outputFormatTrack
        return settings
    }
}
