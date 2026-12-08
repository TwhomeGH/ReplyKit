import Foundation

/// ReplyKit 的 Darwin 事件已分類成具名事件。
///
/// `SampleHandler` 不再直接比對裸字串；新增事件時只需要在 router 增加 mapping，
/// 事件處理本身仍留在 handler，避免一次把 RTMP／mixer 的所有依賴搬出。
enum BroadcastEvent: Equatable {
    case volumeRefresh
    case runtimeDebugConfig
    case socketRetry
    case rotateDebug
    case timeDebug
    case pipelineLog
    case rotateOriginal
    case videoReconfig
    case rotate
    case socketLog
    case changeBitControl
    case bitRateChanged
    case logURL
    case logMode
    case logPage
    case videoSettingsInspect
    case outputWidth
    case outputHeight
    case enableLog
    case audioPage
    case pauseStream
    case resumeStream
    case overlayConfig
}

/// 把 Darwin notification 名稱轉成 `BroadcastEvent`。
///
/// 這裡只做 pure mapping，不讀寫 UserDefaults、不啟動 Task，方便日後獨立測試。
enum BroadcastEventRouter {
    static func event(for name: String) -> BroadcastEvent? {
        if name == RuntimeDebugConfig.notificationName {
            return .runtimeDebugConfig
        }
        if name == OverlayConfigStore.notificationName {
            return .overlayConfig
        }

        switch name {
        case "micVolumeChanged", "appVolumeChanged", "micAdd", "appAdd":
            return .volumeRefresh
        case "SocketRetry":
            return .socketRetry
        case "DebugRotate":
            return .rotateDebug
        case "DebugTime":
            return .timeDebug
        case "DebugPipeline":
            return .pipelineLog
        case "RotateOriginal":
            return .rotateOriginal
        case "VideoReconfig":
            return .videoReconfig
        case "Rotate":
            return .rotate
        case "SocketLog":
            return .socketLog
        case "ChangeBit":
            return .changeBitControl
        case "bitRateChange":
            return .bitRateChanged
        case "logURL":
            return .logURL
        case "logMode":
            return .logMode
        case "onlogPage":
            return .logPage
        case "VideoSet":
            return .videoSettingsInspect
        case "OutW":
            return .outputWidth
        case "OutH":
            return .outputHeight
        case "Enablelog":
            return .enableLog
        case "onAudioPage":
            return .audioPage
        case "PauseStream":
            return .pauseStream
        case "ResumeStream":
            return .resumeStream
        default:
            return nil
        }
    }
}
