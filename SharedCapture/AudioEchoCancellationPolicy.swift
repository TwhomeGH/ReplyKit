import Foundation

/// 目前音訊來源；只用來決定 AEC 由哪一層負責，不代表 UI 的擷取後端設定。
enum AudioCapturePath: String, Sendable, Equatable {
    case replayKit
    case screenCaptureKit
}

/// 回音消除的實際執行位置。
enum AudioEchoCancellationEngine: String, Sendable, Equatable {
    case none
    case haishinKitMixer
    case replayKitDSP
}

/// 依「來源 + 原音開關 + 回音消除開關」決定唯一 AEC 引擎。
///
/// ReplayKit 的兩條音訊路徑互斥：
/// - 原音模式沒有 AudioEngine，由 HaishinKit mixer AEC 處理。
/// - DSP 模式已由 ReplyKit AudioEngine 處理，不能再讓 mixer 重複做一次。
enum AudioEchoCancellationPolicy {
    /// 解析目前應啟用的 AEC；不使用時固定回傳 `.none`。
    static func resolve(
        path: AudioCapturePath,
        useOriginalAudio: Bool,
        echoCancellationEnabled: Bool
    ) -> AudioEchoCancellationEngine {
        guard echoCancellationEnabled else { return .none }
        switch path {
        case .replayKit:
            return useOriginalAudio ? .haishinKitMixer : .replayKitDSP
        case .screenCaptureKit:
            return .none
        }
    }
}
