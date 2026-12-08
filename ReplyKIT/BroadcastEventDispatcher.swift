import Foundation

/// 把 `BroadcastEvent` 分派給六個獨立 handler。
final class BroadcastEventDispatcher {
    private let audio: AudioEventHandler
    private let runtimeDebug: RuntimeDebugEventHandler
    private let streamConfiguration: StreamConfigurationEventHandler
    private let logging: LoggingEventHandler
    private let playback: PlaybackEventHandler
    private let overlay: OverlayEventHandler

    init(host: BroadcastEventHost) {
        audio = AudioEventHandler(host: host)
        runtimeDebug = RuntimeDebugEventHandler(host: host)
        streamConfiguration = StreamConfigurationEventHandler(host: host)
        logging = LoggingEventHandler(host: host)
        playback = PlaybackEventHandler(host: host)
        overlay = OverlayEventHandler(host: host)
    }

    func handle(eventName: String) {
        guard let event = BroadcastEventRouter.event(for: eventName) else { return }
        switch event {
        case .volumeRefresh, .audioPage:
            audio.handle(event)
        case .runtimeDebugConfig, .rotateDebug, .timeDebug, .pipelineLog, .rotateOriginal, .rotate:
            runtimeDebug.handle(event)
        case .socketRetry, .videoReconfig, .changeBitControl, .bitRateChanged, .logURL, .logMode, .videoSettingsInspect, .outputWidth, .outputHeight, .enableLog:
            streamConfiguration.handle(event)
        case .socketLog, .logPage:
            logging.handle(event)
        case .pauseStream, .resumeStream:
            playback.handle(event)
        case .overlayConfig:
            overlay.handle(event)
        }
    }
}
