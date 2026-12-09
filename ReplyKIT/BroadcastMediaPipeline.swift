import Foundation
import HaishinKit
import RTMPHaishinKit

/// `BroadcastMediaPipeline` 需要的宿主能力。
protocol BroadcastMediaPipelineHost: AnyObject, Sendable {
    var rtmpStream: RTMPStream! { get }
    var appVolume: Float { get }
    var micVolume: Float { get }
    var appAddVolume: Float { get }
    var micAddVolume: Float { get }

    func applyAllVideoSettings(width: Int, height: Int, stream: RTMPStream?, setSize: Bool) async -> Bool
    func stopBroadcastWithError(_ message: String)
}

/// 影片／音訊 processor、MediaMixer 與相關設定。
final class BroadcastMediaPipeline: @unchecked Sendable {
    private let capturePipeline = CaptureMediaPipeline()
    private weak var host: BroadcastMediaPipelineHost?

    var mixer: MediaMixer { capturePipeline.mixer }
    var audioProcessor: AudioProcessor?
    var videoProcessor: VideoFrameProcessor?
    var volumeNotifier: VolumeNotifier?
    var processorsInitialized = false
    var didConfigureAudio = true
    private var streamStatus: MyStreamBitRateStrategy?

    init(host: BroadcastMediaPipelineHost) {
        self.host = host
    }

    func configureVideo_init() async {
        guard let host else { return }
        // Video settings



        await mixer.setSessionPreset(.inputPriority)

        // Video mixer passthrough
        var videoMixerSettings = await mixer.videoMixerSettings
        videoMixerSettings.mode = .passthrough


        await mixer.setVideoMixerSettings(videoMixerSettings)

        // 初始 buffer count（auto mode 下 videoSize 變更時會自動重算）
        let bufferPolicy = VideoBufferPolicy.resolve(
            rawValue: RPConfig.shared.state.BufferCount)
        await host.rtmpStream.setVideoInputBufferCounts(bufferPolicy.rawValue)
        let inputBuffer = VideoInputBufferSettings.load(from: SharedDefaults.group, source: .replayKit)
        await host.rtmpStream.setVideoInputBufferLimits(bytes: inputBuffer.budgetBytes,
                                                  duration: inputBuffer.duration)

        // 在 frame 到來前先用 socket 配置設定 encoder video size。
        // OD/odst 是最終畫布輸出；AD/dst 只作為 GPU 中間處理尺寸。
        var encoderW: Int
        var encoderH: Int
        if RPConfig.shared.state.ODWidth > 0 && RPConfig.shared.state.ODHeight > 0 {
            encoderW = RPConfig.shared.state.ODWidth
            encoderH = RPConfig.shared.state.ODHeight
        } else if RPConfig.shared.state.ADWidth > 0 && RPConfig.shared.state.ADHeight > 0 {
            encoderW = RPConfig.shared.state.ADWidth
            encoderH = RPConfig.shared.state.ADHeight
        } else if let fixedCanvas = (StreamFramePolicy(rawValue: RPConfig.shared.state.streamFramePolicy)
            ?? .standard).fixedCanvas {
            encoderW = Int(fixedCanvas.width)
            encoderH = Int(fixedCanvas.height)
        } else if RPConfig.shared.enableSocketLog {
            encoderW = 0
            encoderH = 0
            sendlog(message: "socket 模式未取得尺寸，跳過 App Group fallback")
        } else {
            // fallback: 讀取 App Group 中上次設定的值
            let outW = SharedDefaults.group?.integer(forKey: "odstW") ?? 0
            let outH = SharedDefaults.group?.integer(forKey: "odstH") ?? 0
            if outW > 0 && outH > 0 {
                encoderW = outW
                encoderH = outH
            } else {
                encoderW = SharedDefaults.group?.integer(forKey: "dstW") ?? 0
                encoderH = SharedDefaults.group?.integer(forKey: "dstH") ?? 0
            }
            if encoderW > 0 && encoderH > 0 {
                sendlog(message: "使用 UserDefaults fallback encoder: \(encoderW)x\(encoderH)")
            }
        }

        if encoderW > 0 && encoderH > 0 {
            guard await host.applyAllVideoSettings(width: encoderW, height: encoderH, stream: nil, setSize: true) else {
                host.stopBroadcastWithError("影片編碼設定失敗")
                return
            }
            sendlog(message: "預設影片尺寸: \(encoderW)x\(encoderH)")
        } else {
            // 碼率／編碼等設定仍須套用，尺寸留待首幀，不輸出預設 854×480。
            guard await host.applyAllVideoSettings(width: 0, height: 0, stream: nil, setSize: false) else {
                host.stopBroadcastWithError("影片編碼設定失敗")
                return
            }
            sendlog(message: "[ReplayVideoConfiguration] stage=awaitingSource mode=auto")
        }

    }

    func configureAudio() async {
        guard let host else { return }
        // Audio settings
        // ReplyKit 目前固定用 App 軌當時鐘；之後若要改成 mic 優先，
        // 只需把 preference 換成 .microphoneWhenAvailable。
        var audioSettings = CaptureMediaPipeline.audioSettings(
            from: await mixer.audioMixerSettings,
            microphone: true,
            preference: .appTrack)

        if RPConfig.shared.state.enableEchoFix {

            audioSettings.isEchoCancellationEnabled = true // 使用原始啟用預設回音消除
            audioSettings.echoCancellationReferenceTrack = 0   // app（track 0）

            sendlog(message: "使用原始音訊 內建回音消除 Echo啟用")

        }



        var audioSet = await host.rtmpStream.audioSettings

        // 開播時讀取共用偏好；自動維持 RTMP 建議值，固定選項只改碼率。
        let audioBitrate = StreamAudioBitrate.load(from: SharedDefaults.group ?? .standard)
        audioSet.bitRate = audioBitrate.resolve(recommended: AudioCodecSettings.recommendedRtmpBitrate)
        audioSet.format = AudioCodecSettings.recommendedRtmpFormat

        do {
            try await host.rtmpStream.setAudioSettings(audioSet)
            sendlog(message: "Audio設定已套用: format=\(audioSet.format.audioDescription) bitrate=\(audioSet.bitRate / 1000)kbps policy=\(audioBitrate.rawValue)")
        } catch {
            sendlog(message: "Audio設定套用失敗: \(error)")
        }

        await mixer.setAudioMixerSettings(audioSettings)

        // 初始值保留合法靜音；後續由串行同步器合併更新。
        var initial = await mixer.audioMixerSettings
        initial.tracks[0]?.volume = Float(RPConfig.shared.state.AppVolume)
        initial.tracks[1]?.volume = Float(RPConfig.shared.state.MicVolume)
        await mixer.setAudioMixerSettings(initial)



    }

    func configureMediaMixer() async {
        guard let host else { return }

        streamStatus = MyStreamBitRateStrategy(
            videoBitRate: RPConfig.shared.state.BitRate,
            audioBitRate: (await host.rtmpStream.audioSettings).bitRate
        )

        await host.rtmpStream.setBitRateStrategy(streamStatus)

        await mixer.addOutput(host.rtmpStream)

        didConfigureAudio = false

    }

    func initProcessors() {
        guard let host else { return }

        volumeNotifier = VolumeNotifier()
        sendlog(message: "[Init] volumeNotifier created")


        audioProcessor = AudioProcessor(
                mediaMixer: mixer,
                volumeNotifier: volumeNotifier!,
                appAddVolume: host.appAddVolume,
                micAddVolume: host.micAddVolume,
                appVolume: host.appVolume,
                micVolume: host.micVolume,
                onAudioPage: RPConfig.shared.onAudioPage
            )
        sendlog(message: "[Init] audioProcessor created \(audioProcessor != nil)")

            videoProcessor = VideoFrameProcessor(
                mediaMixer: mixer,
                sendlog: { message in
                    sendlog(message: message)
                }
            )
        sendlog(message: "[Init] videoProcessor created \(videoProcessor != nil)")







    }

    func rebuildAudio() {
        guard let host else { return }
        guard let notifier = volumeNotifier else {
            sendlog(message: "⚠️ rebuildAudio: volumeNotifier 為 nil，跳過重建")
            return
        }
        audioProcessor?.cleanup()
        audioProcessor = nil

        audioProcessor = AudioProcessor(
            mediaMixer: mixer,
            volumeNotifier: notifier,
            appAddVolume: host.appAddVolume,
            micAddVolume: host.micAddVolume,
            appVolume: host.appVolume,
            micVolume: host.micVolume,
            onAudioPage: RPConfig.shared.onAudioPage
        )
        sendlog(message: "[Rebuild] audioProcessor 重建 \(audioProcessor != nil)")

    }

    func rebuildVideo() {
        guard let host else { return }
        videoProcessor?.cleanup()
        videoProcessor = nil

        videoProcessor = VideoFrameProcessor(
            mediaMixer: mixer,
            sendlog: { message in
                sendlog(message: message)
            }
        )
        sendlog(message: "[Rebuild] videoProcessor 重建 \(videoProcessor != nil)")

    }
}
