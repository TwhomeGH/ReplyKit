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
        let inputBuffer = VideoInputBufferSettings.resolve(
            budgetMB: RPConfig.shared.state.replayKitVideoBufferMB,
            durationMS: RPConfig.shared.state.replayKitVideoBufferDurationMS,
            source: .replayKit)
        await host.rtmpStream.setVideoInputBufferLimits(bytes: inputBuffer.budgetBytes,
                                                  duration: inputBuffer.duration)
        sendlog(message: "[VideoInput] replayKit buffer=\(inputBuffer.budgetMB)MB/\(inputBuffer.durationMS)ms")

        // 在 frame 到來前先用同一份幾何 plan 決定 encoder canvas。
        // 政策固定畫布優先；OD 是明確覆寫；AD 只作中間處理，不再變成輸出。
        let state = RPConfig.shared.state
        let policy = StreamFramePolicy(rawValue: state.streamFramePolicy) ?? .standard
        let geometry = CaptureStreamGeometry.resolve(
            output: CGSize(width: state.ODWidth, height: state.ODHeight),
            intermediate: CGSize(width: state.ADWidth, height: state.ADHeight),
            source: nil,
            rotation: CaptureStreamRotation(rawValue: state.Rotate) ?? .none,
            fixedCanvas: policy.fixedCanvas,
            fallback: StreamFramePolicy.standardCanvas,
            fillsCanvas: policy.fillsCanvas)

        if geometry.outputSource == .fallback, policy == .native {
            // native 且尚無來源：先套用碼率／編碼設定，尺寸留待首幀。
            guard await host.applyAllVideoSettings(width: 0, height: 0, stream: nil, setSize: false) else {
                host.stopBroadcastWithError("影片編碼設定失敗")
                return
            }
            sendlog(message: "[ReplayVideoConfiguration] stage=awaitingSource mode=native")
        } else {
            let encoderW = Int(geometry.encoderSize.width)
            let encoderH = Int(geometry.encoderSize.height)
            guard await host.applyAllVideoSettings(width: encoderW, height: encoderH, stream: nil, setSize: true) else {
                host.stopBroadcastWithError("影片編碼設定失敗")
                return
            }
            sendlog(message: "預設影片尺寸: \(encoderW)x\(encoderH) source=\(geometry.outputSource.rawValue) policy=\(policy.rawValue)")
        }

    }

    func configureAudio() async {
        guard let host else { return }
        // Audio settings
        // mic 存在時以 mic 當時鐘；App 軌只提供輸出格式與立體聲。
        // mic 停止時由底層 activeClockTrack fallback 接手 App。
        var audioSettings = CaptureMediaPipeline.audioSettings(
            from: await mixer.audioMixerSettings,
            microphone: true,
            preference: .microphoneWhenAvailable,
            outputSampleRate: RPConfig.shared.state.audioSampleRate,
            outputChannels: StreamAudioChannels.load(from: SharedDefaults.group ?? .standard).channels)

        let aecEngine = AudioEchoCancellationPolicy.resolve(
            path: .replayKit,
            useOriginalAudio: RPConfig.shared.state.isOringinAudio,
            echoCancellationEnabled: RPConfig.shared.state.enableEchoFix)
        audioSettings.isEchoCancellationEnabled = aecEngine == .haishinKitMixer
        if aecEngine == .haishinKitMixer {
            audioSettings.echoCancellationReferenceTrack = 0   // app（track 0）
        }
        sendlog(message: "[AudioAEC] path=replayKit original=\(RPConfig.shared.state.isOringinAudio) requested=\(RPConfig.shared.state.enableEchoFix) engine=\(aecEngine.rawValue)")



        var audioSet = await host.rtmpStream.audioSettings

        // 開播時讀取共用偏好；自動維持 RTMP 建議值，固定選項只改碼率。
        let audioBitrate = StreamAudioBitrate.load(from: SharedDefaults.group ?? .standard)
        audioSet.bitRate = audioBitrate.resolve(recommended: AudioCodecSettings.recommendedRtmpBitrate)
        audioSet.format = AudioCodecSettings.recommendedRtmpFormat

        do {
            try await host.rtmpStream.setAudioSettings(audioSet)
            sendlog(message: "Audio設定已套用: format=\(audioSet.format.audioDescription) bitrate=\(audioSet.bitRate / 1000)kbps policy=\(audioBitrate.rawValue) sampleRate=\(RPConfig.shared.state.audioSampleRate) channels=\(audioSettings.channels)")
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
