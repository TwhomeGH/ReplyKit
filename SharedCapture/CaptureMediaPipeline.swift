import HaishinKit

/// 兩種擷取來源共用 Mixer 建立與音訊軌道慣例。影音來源的轉換留在各自轉接層。
final class CaptureMediaPipeline: Sendable {
    let mixer = MediaMixer(captureSessionMode: .manual, multiTrackAudioMixingEnabled: true)

    /// 依共用政策建立 App／mic 軌並設定混音時鐘。
    ///
    /// - Parameters:
    ///   - original: 原始 mixer 設定。
    ///   - microphone: 是否建立 mic 軌。
    ///   - preference: 時鐘偏好；預設在 mic 存在時使用 mic。
    ///   - outputSampleRate: Mixer 輸出取樣率；由 HaishinKit 重取樣，預設 48 kHz。
    ///   - outputChannels: Mixer 輸出聲道數；預設 stereo，不由 App 軌是否存在推導。
    ///   - microphoneVolume: mic 即時音量；0 時改用 App 作為混音時鐘。
    /// - Returns: 套用軌道、時鐘、取樣率與聲道數後的新設定。
    static func audioSettings(
        from original: AudioMixerSettings,
        microphone: Bool,
        preference: CaptureAudioRoutingPolicy.ClockPreference = .microphoneWhenAvailable,
        outputSampleRate: Float64 = StreamAudioSampleRate.defaultRate,
        outputChannels: UInt32 = StreamAudioChannels.defaultChannels,
        microphoneVolume: Float = 1
    ) -> AudioMixerSettings {
        var settings = original
        settings.tracks[0] = .default
        if microphone { settings.tracks[1] = .default }
        else { settings.tracks.removeValue(forKey: 1) }

        // 混音時鐘由共用政策決定；輸出格式固定取自 App 軌，保留立體聲。
        // 時鐘軌中途停止時，HaishinKit 的 activeClockTrack 會接手。
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: microphone,
            preference: preference,
            microphoneVolume: microphoneVolume)
        // AudioMixerSettings.sampleRate 是 let，必須用完整初始化器重建；
        // 保留原本的 channels、isMuted、AEC 與最大聲道數。
        let updated = AudioMixerSettings(
            sampleRate: outputSampleRate,
            channels: outputChannels,
            isMuted: settings.isMuted,
            mainTrack: decision.mainTrack,
            outputFormatTrack: decision.outputFormatTrack,
            tracks: settings.tracks,
            isEchoCancellationEnabled: settings.isEchoCancellationEnabled,
            echoCancellationReferenceTrack: settings.echoCancellationReferenceTrack)
        var result = updated
        result.maximumNumberOfChannels = settings.maximumNumberOfChannels
        return result
    }
}
