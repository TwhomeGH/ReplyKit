import Foundation

/// 音訊設定頁實際可用的能力；只描述目前擷取來源與設定，不直接改 UI。
struct AudioProcessingCapabilities: Equatable, Sendable {
    let path: AudioCapturePath
    let usesOriginalAudio: Bool
    let echoEngine: AudioEchoCancellationEngine

    /// 目前路徑是否有 ReplayKit 的 DSP 管線（AudioEngine）。
    var supportsDSP: Bool {
        path == .replayKit && !usesOriginalAudio
    }

    /// 「使用原音」只對 ReplayKit 有效；SCK 沒有這條切換。
    var supportsOriginalToggle: Bool {
        path == .replayKit
    }

    /// 回音消除開關本身可用，但實際引擎可能因原音／DSP 而不同。
    var supportsEchoCancellationToggle: Bool {
        path == .replayKit
    }

    /// 降噪、AGC、Metal 都只在 ReplayKit DSP 模式存在。
    var supportsDSPControls: Bool {
        supportsDSP
    }

    static func resolve(
        path: AudioCapturePath,
        usesOriginalAudio: Bool,
        echoCancellationEnabled: Bool
    ) -> Self {
        Self(
            path: path,
            usesOriginalAudio: usesOriginalAudio,
            echoEngine: AudioEchoCancellationPolicy.resolve(
                path: path,
                useOriginalAudio: usesOriginalAudio,
                echoCancellationEnabled: echoCancellationEnabled))
    }
}
