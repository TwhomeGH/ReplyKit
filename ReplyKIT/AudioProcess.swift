//
//  AudioProcess.swift
//  liveAPP
//
//  Created by user on 2025/10/13.
//



import Foundation
import AVFoundation
import Accelerate
import HaishinKit
import os



enum AudioTrackType: UInt8 {
    case app = 0
    case mic = 1
}


// MARK: 音量統計

private func rmsSIMD(from sampleBuffer: CMSampleBuffer) -> Float? {
    guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
          let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
        sendlog(message: "[RMS] missing format description")
        return nil
    }

    let asbd = asbdPointer.pointee
    guard asbd.mFormatID == kAudioFormatLinearPCM else {
        sendlog(message: "[RMS] unsupported formatID=\(asbd.mFormatID)")
        return nil
    }

    var bufferListSize = 0
    var sizingBlockBuffer: CMBlockBuffer?
    let sizingStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer,
        bufferListSizeNeededOut: &bufferListSize,
        bufferListOut: nil,
        bufferListSize: 0,
        blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
        blockBufferOut: &sizingBlockBuffer
    )
    guard sizingStatus == noErr, bufferListSize > 0 else {
        sendlog(message: "[RMS] bufferList sizing failed status=\(sizingStatus)")
        return nil
    }

    let rawBufferList = UnsafeMutableRawPointer.allocate(
        byteCount: bufferListSize,
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { rawBufferList.deallocate() }

    var retainedBlockBuffer: CMBlockBuffer?
    let fillStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer,
        bufferListSizeNeededOut: nil,
        bufferListOut: rawBufferList.assumingMemoryBound(to: AudioBufferList.self),
        bufferListSize: bufferListSize,
        blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
        blockBufferOut: &retainedBlockBuffer
    )
    guard fillStatus == noErr else {
        sendlog(message: "[RMS] bufferList fill failed status=\(fillStatus)")
        return nil
    }

    let audioBuffers = UnsafeMutableAudioBufferListPointer(
        rawBufferList.assumingMemoryBound(to: AudioBufferList.self)
    )
    let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
    let isSignedInteger = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
    let bytesPerSample = max(Int(asbd.mBitsPerChannel / 8), 1)
    var weightedMeanSquare: Double = 0
    var totalSamples = 0

    for audioBuffer in audioBuffers {
        guard let data = audioBuffer.mData, audioBuffer.mDataByteSize > 0 else { continue }
        let sampleCount = Int(audioBuffer.mDataByteSize) / bytesPerSample
        guard sampleCount > 0 else { continue }

        switch (isFloat, isSignedInteger, asbd.mBitsPerChannel) {
        case (true, _, 32):
            let samples = data.bindMemory(to: Float.self, capacity: sampleCount)
            var meanSquare: Float = 0
            vDSP_measqv(samples, 1, &meanSquare, vDSP_Length(sampleCount))
            weightedMeanSquare += Double(meanSquare) * Double(sampleCount)

        case (true, _, 64):
            let samples = data.bindMemory(to: Double.self, capacity: sampleCount)
            var meanSquare: Double = 0
            vDSP_measqvD(samples, 1, &meanSquare, vDSP_Length(sampleCount))
            weightedMeanSquare += meanSquare * Double(sampleCount)

        case (false, true, 16):
            let samples = data.bindMemory(to: Int16.self, capacity: sampleCount)
            var floatSamples = [Float](repeating: 0, count: sampleCount)
            vDSP_vflt16(samples, 1, &floatSamples, 1, vDSP_Length(sampleCount))
            var meanSquare: Float = 0
            vDSP_measqv(floatSamples, 1, &meanSquare, vDSP_Length(sampleCount))
            weightedMeanSquare += Double(meanSquare) * Double(sampleCount)

        case (false, true, 32):
            let samples = data.bindMemory(to: Int32.self, capacity: sampleCount)
            var floatSamples = [Float](repeating: 0, count: sampleCount)
            vDSP_vflt32(samples, 1, &floatSamples, 1, vDSP_Length(sampleCount))
            var meanSquare: Float = 0
            vDSP_measqv(floatSamples, 1, &meanSquare, vDSP_Length(sampleCount))
            weightedMeanSquare += Double(meanSquare) * Double(sampleCount)

        default:
            sendlog(message: "[RMS] unsupported PCM bits=\(asbd.mBitsPerChannel) flags=\(asbd.mFormatFlags)")
            return nil
        }

        totalSamples += sampleCount
    }

    guard totalSamples > 0 else {
        sendlog(message: "[RMS] sampleCount=0")
        return nil
    }

    var rms = sqrt(weightedMeanSquare / Double(totalSamples))
    if !isFloat {
        let peak = pow(2.0, Double(asbd.mBitsPerChannel - 1)) - 1.0
        rms /= peak
    }

    guard rms.isFinite else {
        sendlog(message: "[RMS] non-finite rms")
        return nil
    }

    return Float(min(max(rms, 0.0), 1.0))
}


// MARK: PCM音頻格式 
func pcmBitrate(from sampleBuffer: CMSampleBuffer) -> [String:Any] {
    guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee else {
        return [
            "HZ": 48,
            "Channel":1,
            "BitRate": 12800
        ]
    }

    // 位元率 = 取樣率 * 每樣本位元數 * 聲道數
    let bitRate = Int(asbd.mSampleRate * Double(asbd.mBitsPerChannel * asbd.mChannelsPerFrame))
    return [
        "HZ": asbd.mBitsPerChannel,
        "Channel":asbd.mChannelsPerFrame,
        "BitRate": bitRate
    ]

}


// MARK: 音量更新
final class VolumeNotifier {
    var isActive = true
    private var lastLoggedApp: Float = -1
    private var lastLoggedMic: Float = -1
    private var lastLogTime: Double = -Double.infinity
    private var pendingUpdates = 0

    func cleanup() {
        self.isActive = false
    }

    deinit {
        cleanup()
        sendlog(message: "Audio實時更新清理")
    }

    func updateVolume(app: Float? = nil, mic: Float? = nil) {
        guard isActive else {
            sendlog(message: "[Volume] updateVolume skipped: isActive=false")
            return
        }
        guard app != nil || mic != nil else { return }
        var changed = false
        if let app = app {
            SocketClient.shared.latestAppVolume = app
            SocketClient.shared.updateVolumeTimestamp()
            if !RPConfig.isSideload {
                SharedDefaults.group?.set(app, forKey: "appVolumeLive")
            }
            changed = true
        }
        if let mic = mic {
            SocketClient.shared.latestMicVolume = mic
            SocketClient.shared.updateVolumeTimestamp()
            if !RPConfig.isSideload {
                SharedDefaults.group?.set(mic, forKey: "micVolumeLive")
            }
            changed = true
        }
        guard changed else { return }
        pendingUpdates += 1
        let appValue = SocketClient.shared.latestAppVolume
        let micValue = SocketClient.shared.latestMicVolume
        let now = CFAbsoluteTimeGetCurrent()
        let significantChange = lastLogTime == -Double.infinity
            || abs(appValue - lastLoggedApp) >= 0.02
            || abs(micValue - lastLoggedMic) >= 0.02
        if significantChange || now - lastLogTime >= 30 {
            let elapsed = lastLogTime == -Double.infinity ? 0 : now - lastLogTime
            sendlog(message: "[Volume] app=\(formatLinearVolumeForLog(appValue)) mic=\(formatLinearVolumeForLog(micValue)) updates=\(pendingUpdates) interval=\(String(format: "%.1f", elapsed))s")
            lastLoggedApp = appValue
            lastLoggedMic = micValue
            lastLogTime = now
            pendingUpdates = 0
        }
        SocketClient.shared.flushVolumeBatch()
        if !RPConfig.isSideload {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName("LiveVolumeUpdated" as CFString),
                nil, nil, true
            )
        }
    }
}


private let minimumAudibleVolume: Double = 0.0000001

private func clampUnit(_ value: Double) -> Double {
    min(max(value, 0), 1)
}

private func formatLinearVolumeForLog(_ value: Float) -> String {
    let linear = Double(value)
    guard linear > 0 else {
        return "0.00000000 (0%, muted)"
    }

    let decibels = 20 * log10(linear)
    return String(
        format: "%.8f (%.8f%%, %.2f dB)",
        linear,
        linear * 100,
        decibels
    )
}

// MARK: UI 百分比 (0~1) → 真實音量 (0~1)，用 dB 對數曲線控制低音量精度
func percentageToVolume(_ percentage: Double) -> Double {
    let clamped = clampUnit(percentage)
    guard clamped > 0 else { return 0 }

    let minimumDecibels = 20 * log10(minimumAudibleVolume)
    let decibels = minimumDecibels + (0 - minimumDecibels) * clamped
    return pow(10, decibels / 20)
}

// MARK: 真實音量 (0~1) → UI 百分比 (0~1)
func volumeToPercentage(_ volume: Double) -> Double {
    let clamped = clampUnit(volume)
    guard clamped > 0 else { return 0 }
    guard clamped < 1 else { return 1 }

    let minimumDecibels = 20 * log10(minimumAudibleVolume)
    let decibels = max(20 * log10(clamped), minimumDecibels)
    return clampUnit((decibels - minimumDecibels) / -minimumDecibels)
}



// MARK: 音頻線程

actor AudioProcessorActor {
    private let mediaMixer: MediaMixer
    private var volumeNotifier: VolumeNotifier
    private var audioEngine: AudioEngine?
    private var useOriginal: Bool
    private var appAddVolume: Float
    private var micAddVolume: Float
    private var appVolume: Float
    private var micVolume: Float
    private var onAudioPage: Bool
    var rmsInterval: CFTimeInterval = 1.0
    private var gainFloatBuffer: [Float] = []
    private var lastAppRMS: Float = 0
    private var lastMicRMS: Float = 0
    private var lastAppRMSUpdateTime: CFTimeInterval = 0
    private var lastMicRMSUpdateTime: CFTimeInterval = 0
    private var lastAppGainLogTime: CFTimeInterval = 0
    private var lastMicGainLogTime: CFTimeInterval = 0

    init(mediaMixer: MediaMixer,
         volumeNotifier: VolumeNotifier,
         appAddVolume: Float,
         micAddVolume: Float,
         appVolume: Float,
         micVolume: Float,
         onAudioPage: Bool) {
        self.mediaMixer = mediaMixer
        self.volumeNotifier = volumeNotifier
        self.appAddVolume = 1 // 棄用 App 增益，保留原始參考訊號。
        self.micAddVolume = micAddVolume
        self.appVolume = appVolume
        self.micVolume = micVolume
        self.onAudioPage = onAudioPage
        self.useOriginal = RPConfig.shared.state.isOringinAudio

        if !useOriginal {
            audioEngine = AudioEngine(
                micGain: micAddVolume,
                echoFix: RPConfig.shared.state.enableEchoFix,
                noiseFix: RPConfig.shared.state.enableNoiseFix,
                agcFix: RPConfig.shared.state.enableAGCFix,
                metalAudio: RPConfig.shared.state.enableMetalAudio
            )
        }
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer, trackType: AudioTrackType, originalTime: CMSampleTimingInfo) async {
        guard await mediaMixer.isRunning else { return }

        if useOriginal {
            let processed = applyGain(sampleBuffer, trackType: trackType)
            processRMS(processed, trackType: trackType, originalTime: originalTime)
            await mediaMixer.append(processed, track: trackType.rawValue)
        } else {
            audioEngine?.process(sampleBuffer, track: trackType)
            processRMS(sampleBuffer, trackType: trackType, originalTime: originalTime)
            await mediaMixer.append(sampleBuffer, track: trackType.rawValue)
        }
    }



    private enum PCMGainFormat {
        case signedInt16
        case float32

        var logName: String {
            switch self {
            case .signedInt16:
                return "signedInt16"
            case .float32:
                return "float32"
            }
        }
    }

    // useOriginal 預設應接近 passthrough。只有明確、有效的 boost 值，
    // 且確認來源是支援的 PCM 格式時，才原地套用增益。
    func applyGain(_ sampleBuffer: CMSampleBuffer, trackType: AudioTrackType) -> CMSampleBuffer {
        let rawGain = (trackType == .app) ? appAddVolume : micAddVolume
        guard rawGain.isFinite else { return sampleBuffer }
        let gain = min(max(rawGain, 1.0), 30.0)
        guard gain > 1.0 else { return sampleBuffer }
        guard let format = pcmGainFormat(sampleBuffer) else {
            logGainPathIfNeeded(trackType: trackType, message: "skip unsupportedPCM rawGain:\(rawGain)")
            return sampleBuffer
        }
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return sampleBuffer }
        var ptr: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                    totalLengthOut: nil, dataPointerOut: &ptr)
        guard let rawPtr = ptr else { return sampleBuffer }
        let byteCount = CMBlockBufferGetDataLength(blockBuffer)
        let bytesPerSample: Int
        switch format {
        case .signedInt16:
            bytesPerSample = MemoryLayout<Int16>.size
        case .float32:
            bytesPerSample = MemoryLayout<Float>.size
        }
        let sampleCount = byteCount / bytesPerSample
        guard sampleCount > 0 else { return sampleBuffer }

        var g = gain
        switch format {
        case .signedInt16:
            ensureGainBufferCapacity(sampleCount)
            let int16Ptr = UnsafeMutableRawPointer(rawPtr).bindMemory(to: Int16.self, capacity: sampleCount)
            var scale: Float = 1.0 / 32768.0
            var invScale: Float = 32768.0
            var minInt16Float: Float = -32768.0
            var maxInt16Float: Float = 32767.0
            vDSP_vflt16(int16Ptr, 1, &gainFloatBuffer, 1, vDSP_Length(sampleCount))
            vDSP_vsmul(gainFloatBuffer, 1, &scale, &gainFloatBuffer, 1, vDSP_Length(sampleCount))
            vDSP_vsmul(gainFloatBuffer, 1, &g, &gainFloatBuffer, 1, vDSP_Length(sampleCount))
            vDSP_vsmul(gainFloatBuffer, 1, &invScale, &gainFloatBuffer, 1, vDSP_Length(sampleCount))
            vDSP_vclip(gainFloatBuffer, 1, &minInt16Float, &maxInt16Float, &gainFloatBuffer, 1, vDSP_Length(sampleCount))
            vDSP_vfix16(gainFloatBuffer, 1, int16Ptr, 1, vDSP_Length(sampleCount))
            logGainPathIfNeeded(trackType: trackType, format: format, gain: gain, sampleCount: sampleCount)

        case .float32:
            let floatPtr = UnsafeMutableRawPointer(rawPtr).bindMemory(to: Float.self, capacity: sampleCount)
            var minFloat: Float = -1.0
            var maxFloat: Float = 1.0
            vDSP_vsmul(floatPtr, 1, &g, floatPtr, 1, vDSP_Length(sampleCount))
            vDSP_vclip(floatPtr, 1, &minFloat, &maxFloat, floatPtr, 1, vDSP_Length(sampleCount))
            logGainPathIfNeeded(trackType: trackType, format: format, gain: gain, sampleCount: sampleCount)
        }
        return sampleBuffer
    }

    private func pcmGainFormat(_ sampleBuffer: CMSampleBuffer) -> PCMGainFormat? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee else {
            return nil
        }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInteger = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        if asbd.mBitsPerChannel == 16, isSignedInteger, !isFloat {
            return .signedInt16
        }
        if asbd.mBitsPerChannel == 32, isFloat {
            return .float32
        }
        return nil
    }

    private func logGainPathIfNeeded(trackType: AudioTrackType, format: PCMGainFormat, gain: Float, sampleCount: Int) {
        logGainPathIfNeeded(
            trackType: trackType,
            message: String(format: "apply format:%@ gain:%.3f samples:%d", format.logName, Double(gain), sampleCount)
        )
    }

    private func logGainPathIfNeeded(trackType: AudioTrackType, message: String) {
        let now = CACurrentMediaTime()
        let lastLogTime = (trackType == .app) ? lastAppGainLogTime : lastMicGainLogTime
        guard now - lastLogTime > 5.0 else { return }
        if trackType == .app {
            lastAppGainLogTime = now
        } else {
            lastMicGainLogTime = now
        }
        sendlog(message: "[AudioGain] \(trackType) \(message)")
    }

    private func ensureGainBufferCapacity(_ count: Int) {
        if gainFloatBuffer.count < count {
            gainFloatBuffer = [Float](repeating: 0, count: count)
        }
    }

    private func processRMS(_ buffer: CMSampleBuffer, trackType: AudioTrackType, originalTime: CMSampleTimingInfo) {
        let now = CACurrentMediaTime()
        let lastUpdate = (trackType == .app) ? lastAppRMSUpdateTime : lastMicRMSUpdateTime
        guard onAudioPage && now - lastUpdate > rmsInterval || now - lastUpdate > 60.0  else { return }
        if trackType == .app {
            lastAppRMSUpdateTime = now
        } else {
            lastMicRMSUpdateTime = now
        }
        if let rms = rmsSIMD(from: buffer) {
            let userVolume = (trackType == .app) ? appVolume : micVolume
            let normalized = rms * userVolume
            sendlog(message: "[RMS] \(trackType) raw=\(rms) vol=\(userVolume) norm=\(normalized)")
            if trackType == .app {
                lastAppRMS = normalized
                volumeNotifier.updateVolume(app: normalized)
            } else {
                lastMicRMS = normalized
                volumeNotifier.updateVolume(mic: normalized)
            }
        } else {
            sendlog(message: "[RMS] rmsSIMD returned nil for \(trackType)")
        }
    }

    func cleanup() {
        audioEngine?.cleanup()
        audioEngine = nil
    }

    func updateAudioState(micGain: Float? = nil,
                          echoFix: Bool? = nil,
                          noiseFix: Bool? = nil,
                          agcFix: Bool? = nil,
                          metalAudio: Bool? = nil) {
        audioEngine?.updateAudioState(
            micGain: micGain,
            echoFix: echoFix,
            noiseFix: noiseFix,
            agcFix: agcFix,
            metalAudio: metalAudio
        )
    }

    func updateVolumes(micAdd value: Float) {
        micAddVolume = value
    }

    func updateVolumes(appAdd value: Float) {
        appAddVolume = 1 // 舊通知相容入口也不得恢復已退場的增益。
    }

    /// 一次更新兩軌估算所用增益，與控制端成對套用保持一致。
    func setControlVolumes(app: Float, mic: Float, micGain: Float) {
        appVolume = app
        micVolume = mic
        micAddVolume = micGain
        audioEngine?.updateAudioState(micGain: micGain)
    }

    func updateVolumes(mic value: Float) {
        micVolume = value
    }

    func updateVolumes(app value: Float) {
        appVolume = value
    }

    func updatePage(status: Bool) {
        onAudioPage = status
    }
}





final class AudioProcessor {
    private let actor: AudioProcessorActor
    let isActive = true

    init(mediaMixer: MediaMixer,
         volumeNotifier: VolumeNotifier,
         appAddVolume: Float,
         micAddVolume: Float,
         appVolume: Float,
         micVolume: Float,
         onAudioPage: Bool) {
        actor = AudioProcessorActor(
            mediaMixer: mediaMixer,
            volumeNotifier: volumeNotifier,
            appAddVolume: appAddVolume,
            micAddVolume: micAddVolume,
            appVolume: appVolume,
            micVolume: micVolume,
            onAudioPage: onAudioPage
        )
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer, trackType: AudioTrackType, originalTime: CMSampleTimingInfo) {
        Task { await actor.enqueue(sampleBuffer, trackType: trackType, originalTime: originalTime) }
    }

    func updateVolumes(micAdd value: Float) {
        Task { await actor.updateVolumes(micAdd: value) }
    }

    func updateVolumes(appAdd value: Float) {
        Task { await actor.updateVolumes(appAdd: value) }
    }

    /// 等候處理 actor 接受增益後才允許回報套用完成。
    func setControlVolumes(app: Float, mic: Float, micGain: Float) async {
        await actor.setControlVolumes(app: app, mic: mic, micGain: micGain)
    }

    func updateVolumes(mic value: Float) {
        Task { await actor.updateVolumes(mic: value) }
    }

    func updateVolumes(app value: Float) {
        Task { await actor.updateVolumes(app: value) }
    }

    func updatePage(status: Bool) {
        Task { await actor.updatePage(status: status) }
    }

    func updateAudioState(micGain: Float? = nil,
                          echoFix: Bool? = nil,
                          noiseFix: Bool? = nil,
                          agcFix: Bool? = nil,
                          metalAudio: Bool? = nil) {
        Task {
            await actor.updateAudioState(
                micGain: micGain,
                echoFix: echoFix,
                noiseFix: noiseFix,
                agcFix: agcFix,
                metalAudio: metalAudio
            )
        }
    }

    func cleanup() {
        Task { await actor.cleanup() }
    }
}
