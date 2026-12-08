import Foundation
import CoreAudio
import CoreMedia
import HaishinKit
import MachO
import QuartzCore

/// 只提供診斷需要的系統資訊，避免 Health monitor 依賴 SampleHandler。
enum DiagnosticsSystemInfo {
    /// 目前 thermal state（影響 GPU/CPU 降頻 → 掉幀的重要判據）。
    static func thermalStateText() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// Extension process 的 resident memory（MB）。broadcast extension 記憶體上限
    /// 遠低於 main app（~50-150MB），接近上限會觸發系統 kill / GPU throttling。
    static func extensionMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / 1024 / 1024
    }
}

/// ReplayKit 影片健康摘要：每秒取樣，累積 5 秒窗口後送出一筆 VHealth。
final class VideoHealthMonitor {
    private let windowInterval: Double
    private let sampleLock = NSLock()
    private var sampleInputFPS: [Double] = []
    private var sampleProcessedFPS: [Double] = []
    private var sampleDroppedFPS: [Double] = []
    private var sampleTimeoutDelta: UInt64 = 0
    private var lastLogTime: Double = 0
    private var lastFrameCount: Int = 0
    private var lastProcessedCount: Int = 0
    private var lastDroppedCount: Int = 0
    private var lastTimeoutCount: UInt64 = 0

    init(windowInterval: Double = 5.0) {
        self.windowInterval = windowInterval
    }

    /// 在 ReplayKit processSampleBuffer 執行緒呼叫；`frameCount` 是呼叫端累計值。
    func record(timestamp: CMTime, frameCount: Int, processor: VideoFrameProcessor?) {
        let now = timestamp.seconds
        guard now.isFinite, now > 0 else { return }

        if lastLogTime <= 0 {
            let snapshot = processor?.stateSnapshot()
            lastLogTime = now
            lastFrameCount = frameCount
            lastProcessedCount = snapshot?.processedCount ?? 0
            lastDroppedCount = snapshot?.droppedCount ?? 0
            return
        }

        let elapsed = now - lastLogTime
        guard elapsed >= 1.0 else { return }

        let inputDelta = frameCount - lastFrameCount
        let snapshot = processor?.stateSnapshot()
        let processedNow = snapshot?.processedCount ?? 0
        let droppedNow = snapshot?.droppedCount ?? 0
        let processedDelta = processedNow - lastProcessedCount
        let droppedDelta = droppedNow - lastDroppedCount
        let previousTimeoutCount = lastTimeoutCount

        lastLogTime = now
        lastFrameCount = frameCount
        lastProcessedCount = processedNow
        lastDroppedCount = droppedNow

        let inputFPS = Double(inputDelta) / elapsed
        let processedFPS = Double(processedDelta) / elapsed
        let droppedFPS = Double(droppedDelta) / elapsed

        Task { [weak self, processor, previousTimeoutCount] in
            guard let self else { return }
            let diagnostics = await processor?.diagnostics()
            let timeoutNow = diagnostics?.commandStats.timedOut ?? previousTimeoutCount
            let timeoutDelta = timeoutNow >= previousTimeoutCount ? timeoutNow - previousTimeoutCount : 0
            self.lastTimeoutCount = timeoutNow

            guard let window = self.accumulate(
                inputFPS: inputFPS,
                processedFPS: processedFPS,
                droppedFPS: droppedFPS,
                timeoutDelta: timeoutDelta
            ) else { return }

            let inputMin = window.input.min() ?? 0
            let inputAvg = window.input.reduce(0, +) / Double(max(1, window.input.count))
            let inputMax = window.input.max() ?? 0
            let processedMin = window.processed.min() ?? 0
            let processedAvg = window.processed.reduce(0, +) / Double(max(1, window.processed.count))
            let processedMax = window.processed.max() ?? 0
            let droppedAvg = window.dropped.reduce(0, +) / Double(max(1, window.dropped.count))
            let windowTimeoutDelta = window.timeout

            let status: String
            if inputAvg < 20, windowTimeoutDelta == 0, diagnostics?.isActive != false {
                status = "upstream-throttle"
            } else if windowTimeoutDelta > 0 || (diagnostics?.commandStats.inFlight ?? 0) > 2 {
                status = "metal-pressure"
            } else if inputAvg >= 20, processedAvg < inputAvg * 0.6 {
                status = "processor-pressure"
            } else if droppedAvg > 0 {
                status = "processor-drop"
            } else {
                status = "healthy"
            }

            let diagText = diagnostics?.summary ?? "processor:nil"
            let latAvg = diagnostics?.gpuLatency.avgMs ?? 0
            let latMax = diagnostics?.gpuLatency.maxMs ?? 0
            let latP95 = diagnostics?.gpuLatency.p95Ms ?? 0
            let thermalText = DiagnosticsSystemInfo.thermalStateText()
            let memText = DiagnosticsSystemInfo.extensionMemoryMB()

            SocketClient.shared.sendVideoHealth(
                status: status,
                inputFPSMin: inputMin,
                inputFPSAvg: inputAvg,
                inputFPSMax: inputMax,
                processedFPSMin: processedMin,
                processedFPSAvg: processedAvg,
                processedFPSMax: processedMax,
                droppedFPSAvg: droppedAvg,
                latencyAvg: latAvg,
                latencyMax: latMax,
                latencyP95: latP95,
                timeoutDelta: windowTimeoutDelta
            )
            sendlog(
                title: "[VHealth]",
                message: String(
                    format: "%@ win:%.0fs in:[min:%.1f avg:%.1f max:%.1f] proc:[min:%.1f avg:%.1f max:%.1f] drop:%.1f thermal:%@ mem:%.0fMB %@",
                    status,
                    self.windowInterval,
                    inputMin, inputAvg, inputMax,
                    processedMin, processedAvg, processedMax,
                    droppedAvg,
                    thermalText,
                    memText,
                    diagText
                )
            )
        }
    }

    /// 在 processSampleBuffer 執行緒累積樣本；窗口滿時搬出並回傳。
    private func accumulate(
        inputFPS: Double,
        processedFPS: Double,
        droppedFPS: Double,
        timeoutDelta: UInt64
    ) -> (input: [Double], processed: [Double], dropped: [Double], timeout: UInt64)? {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        sampleInputFPS.append(inputFPS)
        sampleProcessedFPS.append(processedFPS)
        sampleDroppedFPS.append(droppedFPS)
        sampleTimeoutDelta &+= timeoutDelta
        guard sampleInputFPS.count >= Int(windowInterval) else { return nil }
        let window = (sampleInputFPS, sampleProcessedFPS, sampleDroppedFPS, sampleTimeoutDelta)
        sampleInputFPS.removeAll()
        sampleProcessedFPS.removeAll()
        sampleDroppedFPS.removeAll()
        sampleTimeoutDelta = 0
        return window
    }
}

/// 只記錄 ReplayKit 輸入音訊格式變化，與串流編碼器的 AAC 設定分開。
final class AudioFormatLogger {
    private var lastFormats: [String: (format: AudioStreamBasicDescription, samples: Int)] = [:]
    private var lastLogTimes: [String: Double] = [:]

    func record(_ buffer: CMSampleBuffer, trackType: AudioTrackType) {
        guard let description = CMSampleBufferGetFormatDescription(buffer),
              let pointer = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { return }
        let format = pointer.pointee
        let samples = CMSampleBufferGetNumSamples(buffer)
        let track = trackType == .app ? "app" : "mic"
        if let previous = lastFormats[track], previous.samples == samples {
            let old = previous.format
            if old.mFormatID == format.mFormatID, old.mFormatFlags == format.mFormatFlags,
               old.mSampleRate == format.mSampleRate, old.mChannelsPerFrame == format.mChannelsPerFrame,
               old.mBitsPerChannel == format.mBitsPerChannel, old.mBytesPerFrame == format.mBytesPerFrame,
               old.mBytesPerPacket == format.mBytesPerPacket, old.mFramesPerPacket == format.mFramesPerPacket {
                return
            }
        }
        let now = CACurrentMediaTime()
        guard now - (lastLogTimes[track] ?? -Double.infinity) >= 5 else { return }
        lastFormats[track] = (format, samples)
        lastLogTimes[track] = now
        let signature = "id:\(format.mFormatID) flags:\(format.mFormatFlags) rate:\(format.mSampleRate) ch:\(format.mChannelsPerFrame) bits:\(format.mBitsPerChannel) bytes/frame:\(format.mBytesPerFrame) bytes/packet:\(format.mBytesPerPacket) frames/packet:\(format.mFramesPerPacket) samples/buffer:\(samples)"
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: format.mFormatID >> $0) }
        let codec = String(bytes: bytes, encoding: .ascii) ?? String(format.mFormatID)
        var detail = "input track:\(track) format:\(codec) \(signature)"
        if format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate > 0, samples > 0 {
            detail += String(format: " duration:%.3fms expected:%.3f buffers/s", Double(samples) / format.mSampleRate * 1000, format.mSampleRate / Double(samples))
        }
        sendlog(title: "[AudioFormat]", message: detail)
    }
}

/// ReplayKit 音訊健康摘要：每軌輸入 FPS、PTS gap、RMS 與底層 mixer 的累計 delta。
final class AudioHealthMonitor {
    private struct Sample {
        var inputElapsed: Double
        var diagnosticsElapsed: Double
        var appFPS: Double
        var micFPS: Double
        var appGapMs: Double
        var micGapMs: Double
        var appAlignDropped: Double
        var micAlignDropped: Double
        var appAlignInserted: Double
        var micAlignInserted: Double
        var appAlignFire: Double
        var micAlignFire: Double
        var appAlignDiff: Double
        var micAlignDiff: Double
        var appSkip: Double
        var micSkip: Double
        var overflowDropped: Double
        var resampleNoData: Double
        var mixerOutputCount: Double
        var appRMS: Double
        var micRMS: Double
        var outCh0RMS: Double
        var outCh1RMS: Double
    }

    private struct DiagCounter {
        var alignDropped = 0
        var alignInserted = 0
        var alignFire = 0
        var skip = 0
        var overflow = 0
        var noData = 0
    }

    private let windowInterval: Double
    private let queue: DispatchQueue
    private var samples: [Sample] = []
    private var lastHealthTime: Double = 0
    private var appFrameCount = 0
    private var micFrameCount = 0
    private var lastAppFrameCount = 0
    private var lastMicFrameCount = 0
    private var lastAppPTS: Double = 0
    private var lastMicPTS: Double = 0
    private var appGapMax: Double = 0
    private var micGapMax: Double = 0
    private var lastDiagByTrack: [UInt8: DiagCounter] = [:]
    private var lastMixerOutputFrames = 0
    private var lastDiagnosticsTime: Double?

    init(windowInterval: Double = 5.0) {
        self.windowInterval = windowInterval
        self.queue = DispatchQueue(label: "com.replykit.ahealth")
    }

    func record(trackType: AudioTrackType, timing: CMSampleTimingInfo, mixer: MediaMixer) {
        let pts = timing.presentationTimeStamp.seconds
        let now = CACurrentMediaTime()

        switch trackType {
        case .app:
            appFrameCount += 1
            if pts.isFinite, lastAppPTS > 0, pts > lastAppPTS {
                appGapMax = max(appGapMax, (pts - lastAppPTS) * 1000.0)
            }
            if pts.isFinite { lastAppPTS = pts }
        case .mic:
            micFrameCount += 1
            if pts.isFinite, lastMicPTS > 0, pts > lastMicPTS {
                micGapMax = max(micGapMax, (pts - lastMicPTS) * 1000.0)
            }
            if pts.isFinite { lastMicPTS = pts }
        }

        guard now.isFinite, now > 0 else { return }
        if lastHealthTime <= 0 {
            lastHealthTime = now
            lastAppFrameCount = appFrameCount
            lastMicFrameCount = micFrameCount
            return
        }
        let elapsed = now - lastHealthTime
        guard elapsed >= 1.0 else { return }

        let appDelta = appFrameCount - lastAppFrameCount
        let micDelta = micFrameCount - lastMicFrameCount
        let appGap = appGapMax
        let micGap = micGapMax
        lastHealthTime = now
        lastAppFrameCount = appFrameCount
        lastMicFrameCount = micFrameCount
        appGapMax = 0
        micGapMax = 0

        let appFPS = Double(appDelta) / elapsed
        let micFPS = Double(micDelta) / elapsed
        let appRMS = Double(SocketClient.shared.latestAppVolume)
        let micRMS = Double(SocketClient.shared.latestMicVolume)

        Task { [weak self] in
            guard let self else { return }
            let diag = await mixer.audioPipelineDiagnostics()
            let diagnosticsTime = CACurrentMediaTime()
            self.queue.async {
                self.finalize(
                    inputElapsed: elapsed,
                    diagnosticsTime: diagnosticsTime,
                    appFPS: appFPS,
                    micFPS: micFPS,
                    appGapMs: appGap,
                    micGapMs: micGap,
                    appRMS: appRMS,
                    micRMS: micRMS,
                    diag: diag
                )
            }
        }
    }

    /// 只在 `queue` 上執行；把累計診斷轉成 delta、累積 5 秒窗口後彙總送出。
    private func finalize(
        inputElapsed: Double,
        diagnosticsTime: Double,
        appFPS: Double,
        micFPS: Double,
        appGapMs: Double,
        micGapMs: Double,
        appRMS: Double,
        micRMS: Double,
        diag: AudioPipelineDiagnostics
    ) {
        if let previous = lastDiagnosticsTime, diagnosticsTime <= previous { return }
        let diagnosticsElapsed = lastDiagnosticsTime.map { diagnosticsTime - $0 }
        lastDiagnosticsTime = diagnosticsTime
        let appTrack = diag.tracks.first { $0.trackId == 0 }
        let micTrack = diag.tracks.first { $0.trackId == 1 }
        var appCounter = lastDiagByTrack[0] ?? DiagCounter()
        var micCounter = lastDiagByTrack[1] ?? DiagCounter()

        let appAlignDropped = Double(max(0, (appTrack?.alignDroppedSamples ?? 0) - appCounter.alignDropped))
        let micAlignDropped = Double(max(0, (micTrack?.alignDroppedSamples ?? 0) - micCounter.alignDropped))
        let appAlignInserted = Double(max(0, (appTrack?.alignInsertedSamples ?? 0) - appCounter.alignInserted))
        let micAlignInserted = Double(max(0, (micTrack?.alignInsertedSamples ?? 0) - micCounter.alignInserted))
        let appAlignFire = Double(max(0, (appTrack?.alignFireCount ?? 0) - appCounter.alignFire))
        let micAlignFire = Double(max(0, (micTrack?.alignFireCount ?? 0) - micCounter.alignFire))
        let appAlignDiff = Double(abs(appTrack?.lastAlignDiff ?? 0))
        let micAlignDiff = Double(abs(micTrack?.lastAlignDiff ?? 0))
        let appSkip = Double(max(0, (appTrack?.skipInsertedSamples ?? 0) - appCounter.skip))
        let micSkip = Double(max(0, (micTrack?.skipInsertedSamples ?? 0) - micCounter.skip))
        let overflowDropped = Double(
            max(0, (appTrack?.overflowDroppedSamples ?? 0) - appCounter.overflow)
                + max(0, (micTrack?.overflowDroppedSamples ?? 0) - micCounter.overflow)
        )
        let resampleNoData = Double(
            max(0, (appTrack?.resampleNoDataCount ?? 0) - appCounter.noData)
                + max(0, (micTrack?.resampleNoDataCount ?? 0) - micCounter.noData)
        )
        let mixerOutputDelta = max(0, diag.mixerOutputFrames - lastMixerOutputFrames)
        let outCh0RMS = Double(diag.outputChannelRMS.first ?? 0)
        let outCh1RMS = Double(diag.outputChannelRMS.count > 1 ? diag.outputChannelRMS[1] : 0)

        appCounter.alignDropped = appTrack?.alignDroppedSamples ?? appCounter.alignDropped
        appCounter.alignInserted = appTrack?.alignInsertedSamples ?? appCounter.alignInserted
        appCounter.alignFire = appTrack?.alignFireCount ?? appCounter.alignFire
        appCounter.skip = appTrack?.skipInsertedSamples ?? appCounter.skip
        appCounter.overflow = appTrack?.overflowDroppedSamples ?? appCounter.overflow
        appCounter.noData = appTrack?.resampleNoDataCount ?? appCounter.noData
        micCounter.alignDropped = micTrack?.alignDroppedSamples ?? micCounter.alignDropped
        micCounter.alignInserted = micTrack?.alignInsertedSamples ?? micCounter.alignInserted
        micCounter.alignFire = micTrack?.alignFireCount ?? micCounter.alignFire
        micCounter.skip = micTrack?.skipInsertedSamples ?? micCounter.skip
        micCounter.overflow = micTrack?.overflowDroppedSamples ?? micCounter.overflow
        micCounter.noData = micTrack?.resampleNoDataCount ?? micCounter.noData
        lastDiagByTrack[0] = appCounter
        lastDiagByTrack[1] = micCounter
        lastMixerOutputFrames = diag.mixerOutputFrames

        guard let diagnosticsElapsed, diagnosticsElapsed > 0 else { return }

        samples.append(
            Sample(
                inputElapsed: inputElapsed, diagnosticsElapsed: diagnosticsElapsed,
                appFPS: appFPS, micFPS: micFPS,
                appGapMs: appGapMs, micGapMs: micGapMs,
                appAlignDropped: appAlignDropped, micAlignDropped: micAlignDropped,
                appAlignInserted: appAlignInserted, micAlignInserted: micAlignInserted,
                appAlignFire: appAlignFire, micAlignFire: micAlignFire,
                appAlignDiff: appAlignDiff, micAlignDiff: micAlignDiff,
                appSkip: appSkip, micSkip: micSkip,
                overflowDropped: overflowDropped, resampleNoData: resampleNoData,
                mixerOutputCount: Double(mixerOutputDelta),
                appRMS: appRMS, micRMS: micRMS,
                outCh0RMS: outCh0RMS, outCh1RMS: outCh1RMS
            )
        )

        guard samples.reduce(0, { $0 + $1.diagnosticsElapsed }) >= windowInterval else { return }
        let window = samples
        samples.removeAll()
        let inputDuration = window.reduce(0) { $0 + $1.inputElapsed }
        let diagnosticsDuration = window.reduce(0) { $0 + $1.diagnosticsElapsed }

        func stat(_ keyPath: (Sample) -> Double) -> (min: Double, avg: Double, max: Double) {
            let values = window.map(keyPath)
            let avg = window.reduce(0) { $0 + keyPath($1) * $1.inputElapsed } / inputDuration
            return (values.min() ?? 0, avg, values.max() ?? 0)
        }

        let appStat = stat { $0.appFPS }
        let micStat = stat { $0.micFPS }
        let alignDropped = window.reduce(0) { $0 + $1.appAlignDropped + $1.micAlignDropped }
        let alignInserted = window.reduce(0) { $0 + $1.appAlignInserted + $1.micAlignInserted }
        let alignFire = window.reduce(0) { $0 + $1.appAlignFire + $1.micAlignFire }
        let alignDiffMax = window.map { max($0.appAlignDiff, $0.micAlignDiff) }.max() ?? 0
        let skip = window.reduce(0) { $0 + $1.appSkip + $1.micSkip }
        let noData = window.reduce(0) { $0 + $1.resampleNoData }
        let overflow = window.reduce(0) { $0 + $1.overflowDropped }
        let gapMax = window.map { max($0.appGapMs, $0.micGapMs) }.max() ?? 0
        let mixerOutFPS = window.reduce(0) { $0 + $1.mixerOutputCount } / diagnosticsDuration
        let appRMSAvg = window.reduce(0) { $0 + $1.appRMS } / Double(max(1, window.count))
        let micRMSAvg = window.reduce(0) { $0 + $1.micRMS } / Double(max(1, window.count))
        let outCh0Avg = window.reduce(0) { $0 + $1.outCh0RMS } / Double(max(1, window.count))
        let outCh1Avg = window.reduce(0) { $0 + $1.outCh1RMS } / Double(max(1, window.count))

        let status: String
        if appStat.avg < 20, micStat.avg < 20 {
            status = "input-idle"
        } else if alignFire / diagnosticsDuration >= 1 {
            status = "align-churn"
        } else if alignDropped > 0 {
            status = "align-drop"
        } else if overflow > 0 {
            status = "buffer-overflow"
        } else if noData > 0 {
            status = "underrun"
        } else if skip > 0 || gapMax > 100 {
            status = "source-gap"
        } else {
            status = "healthy"
        }

        SocketClient.shared.sendAudioHealth(
            status: status,
            appInputFPSMin: appStat.min, appInputFPSAvg: appStat.avg, appInputFPSMax: appStat.max,
            micInputFPSMin: micStat.min, micInputFPSAvg: micStat.avg, micInputFPSMax: micStat.max,
            appGapMaxMs: gapMax,
            alignDroppedPerSec: alignDropped / diagnosticsDuration,
            alignInsertedPerSec: alignInserted / diagnosticsDuration,
            alignFirePerSec: alignFire / diagnosticsDuration,
            alignDiffMaxSamples: alignDiffMax,
            skipInsertedPerSec: skip / diagnosticsDuration,
            overflowDroppedPerSec: overflow / diagnosticsDuration,
            resampleNoDataPerSec: noData / diagnosticsDuration,
            mixerOutputFPS: mixerOutFPS,
            appRMS: appRMSAvg,
            micRMS: micRMSAvg,
            outChannels: diag.outputChannels,
            outCh0RMS: outCh0Avg,
            outCh1RMS: outCh1Avg
        )
        sendlog(
            title: "[AHealth]",
            message: String(
                format: "%@ win:%.3fs unit:buffers/s app:[%.1f %.1f %.1f] mic:[%.1f %.1f %.1f] gapMax:%.0fms alignDrop:%.0f alignIns:%.0f alignFire:%.0f alignDiff:%.0f skip:%.0f noData:%.0f mixOut:%.1f buffers/s rms[app:%.3f mic:%.3f] out[ch:%ld L:%.3f R:%.3f]",
                status,
                diagnosticsDuration,
                appStat.min, appStat.avg, appStat.max,
                micStat.min, micStat.avg, micStat.max,
                gapMax, alignDropped, alignInserted, alignFire, alignDiffMax, skip, noData, mixerOutFPS,
                appRMSAvg, micRMSAvg,
                diag.outputChannels, outCh0Avg, outCh1Avg
            )
        )
    }
}
