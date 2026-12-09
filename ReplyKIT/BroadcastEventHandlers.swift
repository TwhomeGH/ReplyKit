import CoreGraphics
import Foundation
import HaishinKit
import RTMPHaishinKit

/// AudioEventHandler 只處理對應領域的 BroadcastEvent。
final class AudioEventHandler {
    private weak var host: BroadcastEventHost?

    init(host: BroadcastEventHost) {
        self.host = host
    }

    func handle(_ event: BroadcastEvent) {
        guard let host else { return }
        switch event {
        case .volumeRefresh:

            Task { await host.volumeSync.requestRefresh() }
        case .audioPage:

            let APage: Bool
            if RPConfig.isSideload {
                APage = !RPConfig.shared.onAudioPage
            } else {
                APage = SharedDefaults.group?.bool(forKey: "onAudioPage") ?? false
            }
            RPConfig.shared.onAudioPage = APage

            if host.audioProcessor != nil && host.processorsInitialized {
                host.audioProcessor?.updatePage(status: APage)
            }

            break
        default:
            break
        }
    }
}

/// RuntimeDebugEventHandler 只處理對應領域的 BroadcastEvent。
final class RuntimeDebugEventHandler {
    private weak var host: BroadcastEventHost?

    init(host: BroadcastEventHost) {
        self.host = host
    }

    func handle(_ event: BroadcastEvent) {
        guard let host else { return }
        switch event {
        case .runtimeDebugConfig:

            Task {
                guard let config = RuntimeDebugConfig.load(from: SharedDefaults.group) else { return }
                await host.applyRuntimeDebugConfig(config)
            }
        case .rotateDebug:

            Task {
                let enabled = await host.resolveBool("EnableRotatelog", fallback: false)
                host.videoProcessor?.setRotatorDebug(enabled)
                sendlog(message: "[旋轉日誌變化] VideoRotate \(enabled)")
            }
        case .timeDebug:

            Task {
                let enabled = await host.resolveBool("EnableTimeDebug", fallback: false)
                host.videoProcessor?.setRotatorTsDebug(enabled)
                sendlog(message: "[旋轉日誌時間軸檢查] VideoTime \(enabled)")
            }
        case .pipelineLog:

            Task {
                let enabled = await host.resolveBool("EnablePipelineLog", fallback: false)
                RPConfig.shared.enablePipelineLog = enabled
                sendlog(message: "[管線調試日誌] enablePipelineLog \(enabled)")
            }
        case .rotateOriginal:

            Task {
                let enabled = await host.resolveBool("RotateOriginal", fallback: false)
                RPConfig.shared.updateState(RotateOriginal: enabled)
                sendlog(message: "[RotateOriginal 變換] \(enabled)")
            }
        case .rotate:

            Task {
                let rotation = await host.resolveInt("Rotate", fallback: 90)
                RPConfig.shared.updateState(Rotate: rotation)
                let geometry = host.resolvedStreamGeometry(source: nil)
                var videoSettings = await host.rtmpStream.videoSettings
                videoSettings.videoSize = geometry.encoderSize
                await host.mediaMixer.setVideoOrientation(
                    geometry.orientation == .portrait ? .portrait : .landscapeRight)

                sendlog(message: "RVideoSET encoder=\(Int(geometry.encoderSize.width))x\(Int(geometry.encoderSize.height)) capture=\(Int(geometry.captureBufferSize.width))x\(Int(geometry.captureBufferSize.height))")
                sendlog(message: "[Rotate變換] \(rotation)")

                try? await host.rtmpStream.setVideoSettings(videoSettings)
                await host.rtmpStream.restartVideoEncoding(reason: "video Rotate settings updated")
            }
        default:
            break
        }
    }
}

/// StreamConfigurationEventHandler 只處理對應領域的 BroadcastEvent。
final class StreamConfigurationEventHandler {
    private weak var host: BroadcastEventHost?

    init(host: BroadcastEventHost) {
        self.host = host
    }

    func handle(_ event: BroadcastEvent) {
        guard let host else { return }
        switch event {
        case .socketRetry:

            sendlog(message: "收到 SocketRetry，觸發連線")
            SocketClient.shared.connect()

            break
        case .videoReconfig:

            sendlog(message: "[VideoReconfig] 重置視訊設定")
            host.needVideoConfiguration = true
            break
        case .changeBitControl:

            _ = Task {

                var Rlog=SharedDefaults.group?.bool(forKey: "ChangeBit") ?? false

                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "ChangeBit", type: "Bool") {

                        if let av = raw as? Bool {
                            let oldV = Rlog
                            Rlog = av

                            logger.debug("ChangeBit \(av)")
                            sendlog(message: "Socket原始ChangeBit數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("ChangeBit 型別錯誤: \(type(of: raw))")
                        }

                    }
                }

                sendlog(message:"[網路]碼率控制: \(Rlog)")


            }

            break
        case .bitRateChanged:

            _ = Task {

                var newBitRate = SharedDefaults.group?.integer(forKey: "bitRate") ?? StreamBitrateDefaults.defaultVideoBitrate

                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "bitRate", type: "Int") {
                        if let av = raw as? Int {
                            let oldV = newBitRate
                            newBitRate = av
                            logger.debug("bitRateChange \(av)")
                            sendlog(message: "Socket原始bitRate數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("bitRateChange 型別錯誤: \(type(of: raw))")
                        }
                    }
                }

                guard newBitRate > 0 else { return }
                RPConfig.shared.state.BitRate = newBitRate

                var settings = await host.rtmpStream.videoSettings
                settings.bitRate = newBitRate

                try? await host.rtmpStream.setVideoSettings(settings)

                sendlog(message: "bitRateChange: 更新 bitrate=\(newBitRate/1000)kbps")
            }

            break
        case .logURL:

            _ = Task {

                var logM=SharedDefaults.group?.string(
                    forKey: "logURL"
                ) ?? "http://192.168.0.242/post"

                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "logURL", type: "String") {

                        if let av = raw as? String {
                            let oldV = logM
                            logM = av

                            logger.debug("logURL \(av)")
                            sendlog(message: "Socket原始logURL數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("logURL 型別錯誤: \(type(of: raw))")
                        }

                    }
                }

                RPConfig.shared.logURL = logM
                sendlog(message: "LOG URL: \(logM)")

            }

            break
        case .logMode:

            _ = Task {

                var logM=SharedDefaults.group?.integer(forKey: "logMode") ?? 0
                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "logMode", type: "Int") {

                        if let av = raw as? Int {
                            let oldV = logM
                            logM = av

                            logger.debug("logMode \(av)")
                            sendlog(message: "Socket原始logMode數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("logMode 型別錯誤: \(type(of: raw))")
                        }

                    }
                }

                sendlog(message: "LOG Mode \(logM)")

                RPConfig.shared.logMode=logM
                RPConfig.shared.applyLogMode()

            }

            break
        case .videoSettingsInspect:

            Task {
                let mediaSet = await host.mediaMixer.videoInputFormats


                let fps = await host.mediaMixer.frameRate

                let videoSet = await host.rtmpStream.videoSettings

                let track = await host.mediaMixer.videoMixerSettings.mainTrack

                sendlog(message: "FrameRate:\(fps) \nmediaSet:\(mediaSet) \nVTrack:\(track)\nVideoSet:\(videoSet)")



            }

            break
        case .outputWidth:

            Task {
                await host.applyVideoDimensions(trigger: "OutW")
            }

            break
        case .outputHeight:

            Task {
                await host.applyVideoDimensions(trigger: "OutH")
            }

            break
        case .enableLog:

            _ = Task {
                var Enablelog=SharedDefaults.group?.bool(forKey: "Enablelog") ?? false

                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "Enablelog", type: "Bool") {

                        if let av = raw as? Bool {
                            let oldV = Enablelog
                            Enablelog = av

                            logger.debug("EnableLog \(av)")
                            sendlog(message: "Socket原始EnableLog數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("EnableLog 型別錯誤: \(type(of: raw))")
                        }

                    }
                }

                sendlog(message: "開關日誌log \(Enablelog)")
                RPConfig.shared.enableLog=Enablelog


            }


            break
        default:
            break
        }
    }
}

/// LoggingEventHandler 只處理對應領域的 BroadcastEvent。
final class LoggingEventHandler {
    private weak var host: BroadcastEventHost?

    init(host: BroadcastEventHost) {
        self.host = host
    }

    func handle(_ event: BroadcastEvent) {
        guard let host else { return }
        switch event {
        case .socketLog:

            Task {
                let enabled = await host.resolveBool("EnableSocketlog", fallback: false)
                RPConfig.shared.enableSocketLog = enabled
                sendlog(message: "[Socket日誌開關] \(enabled)")
            }
        case .logPage:

            host.updateLogPageState()

            break
        default:
            break
        }
    }
}

/// PlaybackEventHandler 只處理對應領域的 BroadcastEvent。
final class PlaybackEventHandler {
    private weak var host: BroadcastEventHost?

    init(host: BroadcastEventHost) {
        self.host = host
    }

    func handle(_ event: BroadcastEvent) {
        guard let host else { return }
        switch event {
        case .pauseStream:

            // TODO: 這裡不應該調用系統用函數
            //host.broadcastPaused()
            sendlog(message: "你暫停直播畫面！")

            break
        case .resumeStream:

            // TODO: 這裡不應該調用系統用函數
            //host.broadcastResumed()
            sendlog(message: "你恢復了直播畫面！")

            break
        default:
            break
        }
    }
}

/// OverlayEventHandler 只處理對應領域的 BroadcastEvent。
final class OverlayEventHandler {
    private weak var host: BroadcastEventHost?

    init(host: BroadcastEventHost) {
        self.host = host
    }

    func handle(_ event: BroadcastEvent) {
        guard let host else { return }
        switch event {
        case .overlayConfig:

            let config = OverlayConfigStore.load()
            OutputOverlayMetalRenderer.shared.reloadConfig()
            sendlog(message: "Overlay 配置更新 enabled=\(config.enabled) time=\(config.time.enabled) anchor=\(config.time.anchor.rawValue)")
            break
        default:
            break
        }
    }
}
