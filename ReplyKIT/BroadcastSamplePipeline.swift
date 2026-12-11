import AVFoundation
import CoreMedia
import CoreVideo
import HaishinKit
import ReplayKit
import RTMPHaishinKit

/// `BroadcastSamplePipeline` 需要的宿主能力；保持窄介面，避免把整個 SampleHandler 傳進來。
protocol BroadcastSamplePipelineHost: AnyObject, Sendable {
    var rtmpStream: RTMPStream! { get }
    var processorsInitialized: Bool { get }
    var isSessionReady: Bool { get }
    var isStopping: Bool { get }
    var videoProcessor: VideoFrameProcessor? { get }
    var audioProcessor: AudioProcessor? { get }
    var mediaMixer: MediaMixer { get }

    var needVideoConfiguration: Bool { get set }
    var needsReplayKitDimensionReport: Bool { get set }
    var needAudioConfiguration: Bool { get set }
    var didConfigureAudio: Bool { get set }
    var ReplyKitW: Int { get set }
    var ReplyKitH: Int { get set }

    func applyAllVideoSettings(width: Int, height: Int, stream: RTMPStream?, setSize: Bool) async -> Bool
    func stopBroadcastWithError(_ message: String)
    func rebuildVideo()
    func rebuildAudio()
}

/// ReplayKit 樣本入口：計數、首幀尺寸、processor 確保與影片／音訊分派。
/// 真正的編碼與 Mixer 設定仍由 BroadcastMediaPipeline 持有。
final class BroadcastSamplePipeline: @unchecked Sendable {
    private weak var host: BroadcastSamplePipelineHost?
    private let videoConfigurationGate = ReplayVideoConfigurationGate()

    private var lastTimestamp = CMTime.zero
    private var lastlogTime = 0.0
    private var lastlogTimeAudio = 0.0
    private let logInterval: CFTimeInterval = 1.0

    private var videoFrameCount = 0
    private var audioFrameCount = 0

    private let videoHealth = VideoHealthMonitor()
    private let audioHealth = AudioHealthMonitor()
    private let audioFormatLogger = AudioFormatLogger()

    init(host: BroadcastSamplePipelineHost) {
        self.host = host
    }

    func resetVideoConfigurationGate() {
        videoConfigurationGate.reset()
    }

    /// 對應原本 SampleHandler 的 processSampleBuffer；保持既有日誌與 gate 行為。
    func process(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard let host else { return }
        guard sampleBuffer.dataReadiness == .ready else {
            sendlog(message: "ReplyKIT數據流未就緒")
            return
        }

        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: timestamp,
            decodeTimeStamp: CMTime.invalid)
        lastTimestamp = timing.presentationTimeStamp

        switch sampleBufferType {
        case .video:
            if host.needVideoConfiguration || host.needsReplayKitDimensionReport {
                let formatDesc = sampleBuffer.formatDescription
                let dims = formatDesc.map(CMVideoFormatDescriptionGetDimensions)
                    ?? CMVideoDimensions(width: 0, height: 0)

                if let orientationValue = CMGetAttachment(
                    sampleBuffer,
                    key: RPVideoSampleOrientationKey as CFString,
                    attachmentModeOut: nil
                ) as? NSNumber {
                    sendlog(message: "ReplayKit 當前畫面方向: \(orientationValue)")
                }

                if dims.width > 0 && dims.height > 0 {
                    let width = Int(dims.width)
                    let height = Int(dims.height)
                    host.ReplyKitW = height
                    host.ReplyKitH = width

                    if RPConfig.shared.enableSocketLog {
                        SocketClient.shared.sendSettings(key: "ReplyKitWidth", value: height)
                        SocketClient.shared.sendSettings(key: "ReplyKitHeight", value: width)
                    } else {
                        let sharedW = SharedDefaults.group?.integer(forKey: "ReplyKitWidth") ?? 0
                        let sharedH = SharedDefaults.group?.integer(forKey: "ReplyKitHeight") ?? 0
                        logger.debug("Width+H ReplyKit:\(height)x\(width)")
                        logger.debug("Shared \(sharedW)x\(sharedH)")
                        if sharedW != height { SharedDefaults.group?.set(height, forKey: "ReplyKitWidth") }
                        if sharedH != width { SharedDefaults.group?.set(width, forKey: "ReplyKitHeight") }
                    }
                    if host.needVideoConfiguration {
                        videoConfigurationGate.reset()
                    }
                    host.needVideoConfiguration = false
                    host.needsReplayKitDimensionReport = false
                }
                // 無效尺寸保留旗標，等待下一個有效來源影格。
            }

            videoFrameCount += 1
            videoHealth.record(timestamp: timestamp, frameCount: videoFrameCount,
                               processor: host.videoProcessor)

            if videoFrameCount % 1500 == 0 {
                let sinceStart = timestamp.seconds
                let processor = host.videoProcessor
                let snapshot = processor?.stateSnapshot()
                let processorState = snapshot.map { $0.isActive ? "Y" : "INACT." } ?? "N"
                sendlog(message: "[VFrame] #\(videoFrameCount) PTS:\(String(format: "%.3f", sinceStart))s rdy:\(sampleBuffer.dataReadiness == .ready) vp:\(processorState) init:\(host.processorsInitialized) drop:\(snapshot?.droppedCount ?? 0) proc:\(snapshot?.processedCount ?? 0)")
            } else if RPConfig.shared.enablePipelineLog, videoFrameCount % 600 == 0 {
                let sinceStart = timestamp.seconds
                let snapshot = host.videoProcessor?.stateSnapshot()
                sendlog(message: "[Video流水] #\(videoFrameCount) PTS:\(String(format: "%.3f", sinceStart))s vp:\(snapshot != nil ? "Y" : "N") init:\(host.processorsInitialized) drop:\(snapshot?.droppedCount ?? 0) proc:\(snapshot?.processedCount ?? 0)")
            }

            ensureVideoProcessor(sampleBuffer, timing: timing, host: host)

        case .audioApp, .audioMic:
            let trackType: AudioTrackType = sampleBufferType == .audioApp ? .app : .mic
            audioFrameCount += 1
            audioFormatLogger.record(sampleBuffer, trackType: trackType)
            audioHealth.record(trackType: trackType, timing: timing, mixer: host.mediaMixer)

            if audioFrameCount % 1500 == 0 {
                let sinceStart = timestamp.seconds
                let processorState = host.audioProcessor.map { $0.isActive ? "Y" : "INACTIVE" } ?? "N"
                sendlog(message: "[AudioFRAME] #\(audioFrameCount) track:\(trackType) PTS:\(String(format: "%.3f", sinceStart))s ready:\(sampleBuffer.dataReadiness == .ready) ap:\(processorState) init:\(host.processorsInitialized)")
            } else if RPConfig.shared.enablePipelineLog, audioFrameCount % 600 == 0 {
                let sinceStart = timestamp.seconds
                sendlog(message: "[Audio流水] #\(audioFrameCount) track:\(trackType) PTS:\(String(format: "%.3f", sinceStart))s proc:\(host.audioProcessor != nil ? "Y" : "N") init:\(host.processorsInitialized)")
            }

            if host.needAudioConfiguration && !host.didConfigureAudio {
                host.didConfigureAudio = true
                host.needAudioConfiguration = false
                sendlog(message: "音訊有效!")
            }

            ensureAudioProcessor(sampleBuffer, trackType: trackType, timing: timing, host: host)

        @unknown default:
            sendlog(message: "Unknown SampleBuffer Type!")
        }
    }

    private func ensureVideoProcessor(
        _ buffer: CMSampleBuffer,
        timing: CMSampleTimingInfo,
        host: BroadcastSamplePipelineHost
    ) {
        guard host.processorsInitialized, host.isSessionReady, !host.isStopping,
              let stream = host.rtmpStream else { return }

        if !videoConfigurationGate.isReady {
            guard let image = buffer.imageBuffer else { return }
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            guard width > 0, height > 0, let token = videoConfigurationGate.begin() else { return }
            Task {
                let success = await host.applyAllVideoSettings(width: width, height: height,
                                                               stream: stream, setSize: true)
                guard !host.isStopping, host.rtmpStream === stream else { return }
                videoConfigurationGate.finish(token, succeeded: success)
                if !success { host.stopBroadcastWithError("首幀影片尺寸設定失敗") }
            }
            return
        }

        if let processor = host.videoProcessor, processor.isActive {
            processor.process(buffer, originalTime: timing)
            return
        }

        guard host.processorsInitialized, host.isSessionReady, !host.isStopping else { return }
        guard lastTimestamp.seconds > lastlogTime + logInterval else { return }
        lastlogTime = lastTimestamp.seconds

        if host.videoProcessor == nil {
            sendlog(message: "[Video] ⚠️ 進程不存在！ count:\(videoFrameCount)")
        } else {
            sendlog(message: "[Video] ⚠️ videoProcessor 非 active (GPU 連續逾時)，觸發 rebuild")
        }
        host.rebuildVideo()
    }

    private func ensureAudioProcessor(
        _ buffer: CMSampleBuffer,
        trackType: AudioTrackType,
        timing: CMSampleTimingInfo,
        host: BroadcastSamplePipelineHost
    ) {
        guard host.processorsInitialized, host.isSessionReady, !host.isStopping else { return }
        if let processor = host.audioProcessor {
            processor.enqueue(buffer, trackType: trackType, originalTime: timing)
            return
        }

        guard !host.isStopping else { return }
        guard lastTimestamp.seconds > lastlogTimeAudio + logInterval else { return }
        lastlogTimeAudio = lastTimestamp.seconds

        sendlog(message: "[Audio] ⚠️ 進程不存在！ count:\(audioFrameCount)")
        host.rebuildAudio()
    }
}
