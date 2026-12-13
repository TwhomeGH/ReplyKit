import AVFoundation

/// 限頻監測用 PCM RMS；跨所有聲道取均方根，不套用音量設定或重寫樣本。
enum AudioMeterPCM {
    /// 複製當次樣本，支援 AVAudioPCMBuffer 可表達的 PCM；失敗回傳 nil。
    static func rms(_ sample: CMSampleBuffer) -> Float? {
        guard sample.numSamples > 0, sample.numSamples <= 65536,
              let description = sample.formatDescription,
              let pointer = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { return nil }
        var asbd = pointer.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              let format = AVAudioFormat(streamDescription: &asbd),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(sample.numSamples)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
            frameCount: Int32(sample.numSamples), into: buffer.mutableAudioBufferList) == noErr else { return nil }
        return rms(buffer)
    }

    /// 每個聲道的 RMS；與整體 RMS 不同，能看出左右聲道是否被錯混或只剩單邊。
    static func channelRMS(_ sample: CMSampleBuffer) -> [Float] {
        guard sample.numSamples > 0, sample.numSamples <= 65536,
              let description = sample.formatDescription,
              let pointer = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { return [] }
        var asbd = pointer.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              let format = AVAudioFormat(streamDescription: &asbd),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)) else { return [] }
        buffer.frameLength = AVAudioFrameCount(sample.numSamples)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
            frameCount: Int32(sample.numSamples), into: buffer.mutableAudioBufferList) == noErr else { return [] }
        return channelRMS(buffer)
    }

    /// 每個聲道的 RMS；與整體 RMS 不同，能看出左右聲道是否被錯混或只剩單邊。
    static func channelRMS(_ buffer: AVAudioPCMBuffer) -> [Float] {        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        guard channels > 0, frames > 0 else { return [] }

        var sums = [Double](repeating: 0, count: channels)
        let interleaved = buffer.format.isInterleaved
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let data = buffer.floatChannelData else { return [] }
            for channel in 0..<channels {
                let samples = data[interleaved ? 0 : channel]
                for frame in 0..<frames {
                    let value = Double(samples[interleaved ? frame * channels + channel : frame])
                    sums[channel] += value * value
                }
            }
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData else { return [] }
            for channel in 0..<channels {
                let samples = data[interleaved ? 0 : channel]
                for frame in 0..<frames {
                    let value = Double(samples[interleaved ? frame * channels + channel : frame]) / 32768.0
                    sums[channel] += value * value
                }
            }
        case .pcmFormatInt32:
            guard let data = buffer.int32ChannelData else { return [] }
            for channel in 0..<channels {
                let samples = data[interleaved ? 0 : channel]
                for frame in 0..<frames {
                    let value = Double(samples[interleaved ? frame * channels + channel : frame]) / 2147483648.0
                    sums[channel] += value * value
                }
            }
        default:
            return []
        }
        return sums.map { Float(($0 / Double(frames)).squareRoot()) }
    }

    /// 支援 float32／float64／int16／int32，交錯或平面排列；空或非有限值不視為靜音。
    static func rms(_ buffer: AVAudioPCMBuffer) -> Float? {
        var sum = 0.0
        var count = 0
        for audio in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            guard let data = audio.mData else { return nil }
            let samples = Int(buffer.frameLength) * Int(audio.mNumberChannels)
            func accumulate<T>(_ type: T.Type, scale: Double, value: (T) -> Double) -> Bool {
                guard samples <= Int(audio.mDataByteSize) / MemoryLayout<T>.stride else { return false }
                let values = data.assumingMemoryBound(to: T.self)
                for index in 0..<samples {
                    let normalized = value(values[index]) / scale
                    guard normalized.isFinite else { return false }
                    sum += normalized * normalized
                }
                count += samples
                return true
            }
            let valid: Bool
            switch buffer.format.commonFormat {
            case .pcmFormatFloat32: valid = accumulate(Float.self, scale: 1) { Double($0) }
            case .pcmFormatFloat64: valid = accumulate(Double.self, scale: 1) { $0 }
            case .pcmFormatInt16: valid = accumulate(Int16.self, scale: 32768) { Double($0) }
            case .pcmFormatInt32: valid = accumulate(Int32.self, scale: 2147483648) { Double($0) }
            default: return nil
            }
            guard valid else { return nil }
        }
        guard count > 0 else { return nil }
        let result = Float(sqrt(sum / Double(count)))
        return result.isFinite ? result : nil
    }
}

/// 每個監測來源的區塊統計。單一 buffer 的 RMS 可能剛好落在靜音段，
/// 不能代表整段音訊；這裡累積 blocks、非靜音比例與每聲道 min/max。
struct AudioMeterWindow {
    private(set) var blocks = 0
    private(set) var zeroBlocks = 0
    private var channelSums: [Double] = []
    private var channelMins: [Float] = []
    private var channelMaxs: [Float] = []

    mutating func add(_ sample: CMSampleBuffer) {
        let rms = AudioMeterPCM.channelRMS(sample)
        guard !rms.isEmpty else { return }
        add(rms)
    }

    mutating func add(_ buffer: AVAudioPCMBuffer) {
        let rms = AudioMeterPCM.channelRMS(buffer)
        guard !rms.isEmpty else { return }
        add(rms)
    }

    private mutating func add(_ rms: [Float]) {
        if channelSums.count != rms.count {
            channelSums = [Double](repeating: 0, count: rms.count)
            channelMins = [Float](repeating: .greatestFiniteMagnitude, count: rms.count)
            channelMaxs = [Float](repeating: 0, count: rms.count)
        }
        blocks += 1
        var silent = true
        for channel in 0..<rms.count {            let value = rms[channel]
            channelSums[channel] += Double(value * value)
            channelMins[channel] = min(channelMins[channel], value)
            channelMaxs[channel] = max(channelMaxs[channel], value)
            if value > 0.000001 { silent = false }
        }
        if silent { zeroBlocks += 1 }
    }

    var summary: String {
        guard blocks > 0, !channelSums.isEmpty else { return "blocks=0" }
        let mean = channelSums.map { Float(($0 / Double(blocks)).squareRoot()) }
        return "blocks=\(blocks) zero=\(zeroBlocks) mean=\(mean) min=\(channelMins) max=\(channelMaxs)"
    }
}
