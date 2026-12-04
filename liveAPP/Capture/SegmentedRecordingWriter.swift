#if os(iOS)
import Foundation
@preconcurrency import AVFoundation
import HaishinKit

/// 入列後不再修改的樣本引用；音訊先複製成獨立緩衝再移交。
private struct RecordingSample: @unchecked Sendable { let buffer: CMSampleBuffer }

/// Mixer 回呼只複製／入列；單一消費工作路由片段，佇列保留有限緩衝。
/// 錄製 queue 不得吃滿共用的 capture pixel pool；1080p 24 MiB 約三張，
/// 留至少三張給 processing／推流，超過時記 dropped 而不是讓全域 pool 耗盡。
final class SegmentedRecordingSink: MediaMixerOutput, @unchecked Sendable {

    /// 1080p BGRA 約 8.3 MiB／張；24 MiB 保留三個錄製 frame，低於 poolLimit 6。
    static let queueBudgetBytes = 24 * 1024 * 1024
    /// 錄製樣本最長等待時間；逾時 drop 由 CaptureMailbox 計數。
    static let queueMaxDelaySeconds = 1.0

    let videoTrackId: UInt8? = UInt8.max
    let audioTrackId: UInt8? = UInt8.max
    /// 本場錄影的群組 ID；AVLag 報告用它對應同一批片段。
    let group: UUID
    /// 開始接收錄影樣本的單調時間，供報告標示錄影起點。
    let startedAt = Date()
    private let mailbox: CaptureMailbox<RecordingSample>
    private let worker: Task<Void, Never>

    /// 初始化分片錄製工具
    /// - Parameters:
    ///   - settings: 開錄時固定的編碼與分段設定。
    ///   - library: 管理片段清單與檔案路徑的錄製庫。
    ///   - group: 本場錄影的群組 ID；預設建立新群組。
    ///   - failed: 寫入或收尾失敗時在 MainActor 執行的通知，參數為顯示訊息。
    init(settings: DirectRecordingSettings, library: RecordingLibrary,
         group: UUID = UUID(),
         failed: @escaping @MainActor @Sendable (String) -> Void) {
        self.group = group
        let mailbox = CaptureMailbox<RecordingSample>(budget: Self.queueBudgetBytes,
                                                       maxDelay: Self.queueMaxDelaySeconds)
        self.mailbox = mailbox
        worker = Task {
            let writer = SegmentedRecordingWriter(settings: settings, library: library,
                                                  group: group)
            do {
                for await sample in mailbox.stream() { try await writer.append(sample.buffer) }
                try await writer.finishSegment()
                if settings.autoMerge {
                    // writer.group 不存在需要await的操作
                    let group = writer.group
                    Task { @MainActor in
                        guard let model = RecordingGroup.make(library.recordings).first(where: { $0.id == group }),
                              model.canMerge else { return }
                        guard !model.hasQualityIssue else {
                            library.errorMessage = "分段錄影有影片缺口，已保留原片段但不自動合併。"
                            sendlog(message: "[RecordingMerge] group=\(group) autoMergeSkipped=qualityIssue")
                            return
                        }
                        do { _ = try await library.merge(group: group) }
                        catch {
                            library.errorMessage = "自動合併未完成：" + error.localizedDescription
                            sendlog(message: "[RecordingMerge] group=\(group) autoMergeFailed=\(error)")
                        }
                    }
                }
            } catch {
                mailbox.finish()
                await writer.failed(error)
                await failed("分段錄製已停止：" + error.localizedDescription)
            }
            sendlog(message: "[SegmentedRecording] " + mailbox.summary)
        }
    }
    /// 供低頻率診斷取樣，不產生逐幀日誌。
    var summary: String { mailbox.summary }

    /// 滿足輸出協定；固定接收 Mixer 混合軌道，不執行軌道切換。
    /// - Parameters:
    ///   - id: 要求的軌道 ID；此實作忽略。
    ///   - mediaType: 要求的媒體種類；此實作忽略。
    func selectTrack(_ id: UInt8?, mediaType: CMFormatDescription.MediaType) async {}

    /// 將含影像的視訊樣本入列；缺少影像時略過。
    /// - Parameters:
    ///   - mixer: 提供合成畫面的 Mixer。
    ///   - sampleBuffer: 保留原時間戳的樣本，以像素緩衝區大小估計佇列用量。
    func mixer(_ mixer: MediaMixer, didOutput sampleBuffer: CMSampleBuffer) {
        guard let image = sampleBuffer.imageBuffer else { return }
        mailbox.offer(RecordingSample(buffer: sampleBuffer), bytes: CVPixelBufferGetDataSize(image))
    }

    /// 將 PCM 音訊複製成獨立樣本後入列；時間無效、空音訊或轉換失敗時略過。
    /// - Parameters:
    ///   - mixer: 提供混音結果的 Mixer。
    ///   - buffer: 本次回呼提供的 PCM 音訊。
    ///   - when: 必須含有效 hostTime，用來建立媒體時間戳。
    func mixer(_ mixer: MediaMixer, didOutput buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        guard when.isHostTimeValid, buffer.frameLength > 0 else { return }
        let pts = CMTime(seconds: AVAudioTime.seconds(forHostTime: when.hostTime), preferredTimescale: 1_000_000_000)
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateWithPacketDescriptions(allocator: kCFAllocatorDefault,
            dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: buffer.format.formatDescription, sampleCount: Int(buffer.frameLength),
            presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &sample) == noErr,
            let sample,
            CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: buffer.audioBufferList) == noErr else { return }
        mailbox.offer(RecordingSample(buffer: sample), bytes: CMSampleBufferGetTotalSampleSize(sample), priority: 1)
    }

    /// 先停止接收，再消費已入列的尾端樣本；不取消 writer 收尾。
    func finish() async {
        mailbox.finish(discardPending: false)
        await worker.value
    }
}

/// 每段是一個獨立 AVAssetWriter，確認完成後才把 manifest 標成可播放。
actor RecordingSegmentWriter {

    /// 錄製設定，包含切段秒數與編碼選項。
    private let settings: DirectRecordingSettings
    /// 錄製檔案庫，負責 manifest 與檔案路徑。
    private let library: RecordingLibrary
    /// UUID，所有切段屬於同一組。
    private let group: UUID
    /// 所屬群組中的片段序號，從 1 開始，由路由器分配。
    private let number: Int
    /// 當前切段的寫入器。
    private var writer: AVAssetWriter?
    /// 當前切段的視訊軌道。
    private var video: AVAssetWriterInput?
    /// 當前切段的音訊軌道。
    private var audio: AVAssetWriterInput?
    /// 當前切段的錄製檔案 ID。
    private var id: UUID?
    /// 當前切段的檔案路徑。
    private var url: URL?
    /// 本段首個視訊樣本的 PTS，屬於媒體時間軸，不是日期時間。
    private var start: CMTime = .invalid
    /// 本段最後成功寫入的視訊 PTS；尚未寫入時為 invalid。
    private var lastVideo: CMTime = .invalid
    /// 本段最後成功寫入的音訊 PTS；尚未寫入時為 invalid。
    private var lastAudio: CMTime = .invalid
    /// 本段第一個實際寫入的音訊 PTS；用來量測檔案 A/V 起點。
    private var firstAudio: CMTime = .invalid
    /// 最後一次報告的時間戳（秒）。
    private var lastReport = -Double.infinity
    /// 本段最近成功讀取的檔案大小；讀取失敗時保留，不以零覆寫。
    private var lastKnownBytes: Int64 = 0
    /// 本段最近的容量讀取錯誤，用來抑制連續重複日誌；成功讀取後清除。
    private var sizeReadError: String?

    /// 視訊最後 PTS 的日誌文字；尚未寫入時顯示 unknown。
    private var videoLastText: String {
        lastVideo.isValid ? String(format: "%.6f", lastVideo.seconds) : "unknown"
    }

    /// 音訊結束 PTS 的日誌文字；音訊尚未寫入時顯示 unknown，不用 nan。
    private var audioEndText: String {
        audioEnd.isValid ? String(format: "%.6f", audioEnd.seconds) : "unknown"
    }

    /// 影音尾端差的日誌文字；任一時間軸無效時顯示 unknown。
    private var tailGapText: String {
        guard lastVideo.isValid, audioEnd.isValid else { return "unknown" }
        return String(format: "%.6f", lastVideo.seconds - audioEnd.seconds)
    }

    /// 本段累計的寫入端丟棄數；每段使用獨立 Writer 與計數。
    /// 包含時間戳無效／倒退與輸入未就緒；不含 FPS 篩選、佇列丟棄或音訊轉換失敗。
    private var dropped = 0
    /// 本段成功寫入的視訊樣本數；每段歸零，用來拒絕空片段。
    private var videoCount = 0
    /// 本段成功寫入的音訊樣本數與尾端，用來區分來源停送及寫入丟棄。
    private var audioCount = 0
    private var audioEnd: CMTime = .invalid
    /// 每軌、每種原因分開計數；只在低頻進度與收尾時輸出。
    private var dropReasons: [String: Int] = [:]
    /// 等待 AVAssetWriterInput 可寫的次數與最長毫秒數；不含直接 notReady 丟棄。
    private var readinessVideoWaits = 0
    private var readinessVideoMaxMilliseconds = 0.0
    private var readinessAudioWaits = 0
    private var readinessAudioMaxMilliseconds = 0.0
    /// append 從進入 actor 到完成的耗時，區分 writer 慢與來源停送。
    private var appendCount = 0
    private var appendTotalMilliseconds = 0.0
    private var appendMaxMilliseconds = 0.0
    private var appendOver50Milliseconds = 0
    private var appendOver100Milliseconds = 0
    private var appendOver500Milliseconds = 0

    /// 記錄一次 readiness 等待；低於 0.5ms 不視為等待。
    private func noteReadinessWait(start: Double, video: Bool) {
        let milliseconds = max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000)
        guard milliseconds >= 0.5 else { return }
        if video {
            readinessVideoWaits += 1
            readinessVideoMaxMilliseconds = max(readinessVideoMaxMilliseconds, milliseconds)
        } else {
            readinessAudioWaits += 1
            readinessAudioMaxMilliseconds = max(readinessAudioMaxMilliseconds, milliseconds)
        }
    }

    /// 記錄一次 append 耗時；由 defer 呼叫，包含提前回傳。
    private func noteAppend(start: Double) {
        let milliseconds = max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000)
        appendCount += 1
        appendTotalMilliseconds += milliseconds
        appendMaxMilliseconds = max(appendMaxMilliseconds, milliseconds)
        if milliseconds >= 50 { appendOver50Milliseconds += 1 }
        if milliseconds >= 100 { appendOver100Milliseconds += 1 }
        if milliseconds >= 500 { appendOver500Milliseconds += 1 }
    }

    /// 錄製 writer readiness 與 append 耗時摘要。
    private var readinessText: String {
        let mean = appendCount > 0 ? appendTotalMilliseconds / Double(appendCount) : 0
        return "readiness{videoWaits=\(readinessVideoWaits) videoMaxMs=\(String(format: "%.1f", readinessVideoMaxMilliseconds)) audioWaits=\(readinessAudioWaits) audioMaxMs=\(String(format: "%.1f", readinessAudioMaxMilliseconds))} append{count=\(appendCount) meanMs=\(String(format: "%.1f", mean)) maxMs=\(String(format: "%.1f", appendMaxMilliseconds)) over50ms=\(appendOver50Milliseconds) over100ms=\(appendOver100Milliseconds) over500ms=\(appendOver500Milliseconds)}"
    }

    /// 累加寫入端丟棄原因，避免混淆音訊與視訊。
    private func recordDrop(video: Bool, reason: String) {
        dropped += 1
        dropReasons[(video ? "video." : "audio.") + reason, default: 0] += 1
    }

    /// 限制影格率的工具。
    private var limiter: RecordingFrameRateLimiter

    /// 建立片段狀態，收到首個視訊樣本才開檔；由單一消費工作依序呼叫。
    /// - Parameters:
    ///   - settings: 本次錄製的固定設定快照。
    ///   - library: 在 MainActor 管理錄製紀錄的檔案庫。
    ///   - group: 所屬錄影場次。
    ///   - number: 場次中的片段序號，從 1 開始。
    init(settings: DirectRecordingSettings, library: RecordingLibrary, group: UUID, number: Int) {
        self.group = group
        self.number = number
        self.library = library
        self.settings = settings
        limiter = RecordingFrameRateLimiter(limit: settings.encoding.fpsLimit)
    }

    /// 建立本模組的錯誤；此處不寫入日誌。
    /// - Parameter message: 顯示給使用者的錯誤描述。
    /// - Returns: domain 為 SegmentedRecording、code 為 1 的 NSError。
    private func error(_ message: String) -> NSError {
        NSError(domain: "SegmentedRecording", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// 寫入路由器分配給本段的樣本；分段邊界由路由器管理。
    /// 首個視訊前的音訊會略過；一般輸入未就緒時丟棄，不無限等待。
    /// - Parameter sample: Mixer 輸出的視訊或 PCM 樣本。
    /// - Throws: 開檔、寫入、收尾或首幀等待失敗；等待被取消亦會拋錯。
    func append(_ sample: CMSampleBuffer) async throws {
        let appendStart = ProcessInfo.processInfo.systemUptime
        defer { noteAppend(start: appendStart) }
        let isVideo = sample.imageBuffer != nil
        let pts = sample.presentationTimeStamp
        guard pts.seconds.isFinite else { recordDrop(video: isVideo, reason: "invalidPTS"); return }
        if writer == nil {
            guard isVideo else { return }
            try await begin(sample)
        }
        guard let writer, pts >= start else { recordDrop(video: isVideo, reason: "beforeStart"); return }
        guard writer.status == .writing else { throw writer.error ?? error("編碼器已停止寫入。") }
        let previous = isVideo ? lastVideo : lastAudio
        guard !previous.isValid || pts > previous else { recordDrop(video: isVideo, reason: "nonMonotonic"); return }
        if isVideo && !limiter.accepts(seconds: pts.seconds) { return }
        guard let input = isVideo ? video : audio else { throw error("缺少編碼輸入軌道。") }
        if isVideo && videoCount == 0 {
            let waitStart = ProcessInfo.processInfo.systemUptime
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while !input.isReadyForMoreMediaData && writer.status == .writing && ContinuousClock.now < deadline {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            noteReadinessWait(start: waitStart, video: true)
            guard input.isReadyForMoreMediaData else { throw writer.error ?? error("片段首幀等待編碼器逾時。") }
        }
        // 音訊短暫背壓時給編碼器有限的恢復機會；不讓無聲默默累積。
        if !isVideo && !input.isReadyForMoreMediaData {
            let waitStart = ProcessInfo.processInfo.systemUptime
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(100))
            while !input.isReadyForMoreMediaData && writer.status == .writing && ContinuousClock.now < deadline {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            noteReadinessWait(start: waitStart, video: false)
        }
        guard input.isReadyForMoreMediaData else { recordDrop(video: isVideo, reason: "notReady"); return }
        guard input.append(sample) else { throw writer.error ?? error("媒體樣本寫入失敗。") }
        if isVideo {
            lastVideo = pts
            videoCount += 1
        } else {
            if !firstAudio.isValid { firstAudio = pts }
            lastAudio = pts
            audioCount += 1
            audioEnd = sample.duration.isValid ? pts + sample.duration : pts
        }
        if pts.seconds - lastReport >= 1 {
            lastReport = pts.seconds
            await report(phase: nil)
            if Int(pts.seconds - start.seconds) % 5 == 0 {
                sendlog(message: "[RecordingSegmentTiming] group=\(group) segment=\(number) videoLastPTS=\(videoLastText) audioEndPTS=\(audioEndText) drops=\(dropReasons) \(readinessText)")
            }
        }
    }

    /// 以首個視訊樣本建立 MP4；音訊輸出固定為 AAC、48 kHz、雙聲道、128 kbps。
    /// 自動碼率會省略平均碼率設定，但仍重新編碼。10 秒 fragment 不等於獨立片段。
    /// - Parameter sample: 決定起始 PTS 與來源尺寸的視訊樣本。
    /// - Throws: 檔案庫、設定相容性、輸入軌道或開始寫入錯誤。
    private func begin(_ sample: CMSampleBuffer) async throws {
        guard let image = sample.imageBuffer else { throw error("缺少視訊畫面。") }
        let item = try await library.create()
        id = item.id
        let file = await library.fileURL(for: item.id)
        url = file
        lastKnownBytes = 0
        sizeReadError = nil

        await library.identifySegment(item.id, group: group, number: number)
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        
        self.writer = writer
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        
        let size = settings.canvas ?? settings.encoding.outputSize(CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image)))
        var compression: [String: Any] = [AVVideoMaxKeyFrameIntervalDurationKey: 2, AVVideoAllowFrameReorderingKey: false]
        
        if !settings.automaticBitrate { compression[AVVideoAverageBitRateKey] = settings.encoding.megabits * 1_000_000 }
        
        let videoSettings: [String: Any] = [AVVideoCodecKey: settings.encoding.hevc ? AVVideoCodecType.hevc : .h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compression]
        
        let audioSettings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128000]
        
        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video),
              writer.canApply(outputSettings: audioSettings, forMediaType: .audio) else { throw error("裝置不支援所選錄製設定。") }
        
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings, sourceFormatHint: sample.formatDescription)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        
        video.expectsMediaDataInRealTime = true; audio.expectsMediaDataInRealTime = true
        
        guard writer.canAdd(video), writer.canAdd(audio) else { throw error("無法建立錄製軌道。") }
        writer.add(video); writer.add(audio)
        
        self.video = video; self.audio = audio
        
        guard writer.startWriting() else { throw writer.error ?? error("無法開始錄製。") }
        
        start = sample.presentationTimeStamp
        writer.startSession(atSourceTime: start)
        lastVideo = .invalid; lastAudio = .invalid; videoCount = 0
        limiter = RecordingFrameRateLimiter(limit: settings.encoding.fpsLimit)
        lastReport = -Double.infinity
        await report(phase: .recording)
    }

    /// 完成片段並驗證可播放性；沒有寫入器時直接返回。
    /// 收尾等待 30 秒後要求取消寫入；驗證成功才標記 ready 並清除目前片段狀態。
    /// - Parameter boundary: 舊段的結束 PTS；nil 使用實際已寫入樣本的尾端。
    /// - Throws: 寫入未完成、沒有視訊、資產讀取或可播放性驗證失敗。
    func finishSegment(at boundary: CMTime? = nil) async throws {
        guard let writer else { return }
        let finishStart = ProcessInfo.processInfo.systemUptime
        defer {
            let milliseconds = (ProcessInfo.processInfo.systemUptime - finishStart) * 1000
            sendlog(message: "[SegmentedRecording] group=\(group) segment=\(number) finishMs=\(String(format: "%.1f", milliseconds))")
        }
        await report(phase: .finishing)
        if let boundary { writer.endSession(atSourceTime: boundary) }
        sendlog(message: "[RecordingSegmentTiming] group=\(group) segment=\(number) videoCount=\(videoCount) audioCount=\(audioCount) videoLastPTS=\(videoLastText) audioEndPTS=\(audioEndText) tailGapSeconds=\(tailGapText) drops=\(dropReasons) \(readinessText)")
        video?.markAsFinished(); audio?.markAsFinished()
        let timeout = Task {
            do { try await Task.sleep(nanoseconds: 30_000_000_000); writer.cancelWriting() } catch { }
        }
        await writer.finishWriting()
        timeout.cancel()
        
        guard writer.status == .completed, videoCount > 0 else { throw writer.error ?? error("片段未完整收尾，原檔保留供恢復。") }
        
        guard let segmentURL = self.url else { throw error("缺少片段路徑。") }
        
        let asset = AVURLAsset(url: segmentURL)
        
        let duration = try await asset.load(.duration)
        
        guard try await asset.load(.isPlayable), duration.seconds.isFinite, duration.seconds > 0,
              !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
            throw error("片段可播放性驗證失敗，檔案保留。")
        }
        
        await report(phase: .ready, completedDuration: duration.seconds)
        if let id, lastVideo.isValid, audioEnd.isValid {
            let tailGap = lastVideo.seconds - audioEnd.seconds
            if tailGap < -2 {
                let videoDrops = dropReasons.filter { $0.key.hasPrefix("video.") }.values.reduce(0, +)
                if videoDrops > 0 {
                    await library.markQualityIssue(
                        id,
                        issue: String(format: "影片尾端比音訊少 %.1f 秒，且有 %d 個寫入端影片丟棄；未自動合併。", -tailGap, videoDrops))
                } else {
                    // 靜態畫面／來源 Idle 會讓最後一個 video PTS 停在原地，
                    // 但 audio 仍持續；沒有寫入端 video drop 時不要誤標成片段缺口。
                    sendlog(message: "[SegmentedRecording] group=\(group) segment=\(number) tailGapKind=noWriterDrops tailGap=\(String(format: "%.3f", tailGap))")
                }
            }
        }
        
        sendlog(message: "[SegmentedRecording] group=\(group) segment=\(number) completed dropped=\(dropped)")
        // 清除實例持有的片段狀態；驗證用的 segmentURL 僅是區域快照。
        self.writer = nil
        self.video = nil
        self.audio = nil
        self.id = nil
        self.url = nil
    }
    /// 更新檔案大小、時長與本段的寫入端丟棄數。
    /// - Parameters:
    ///   - phase: 要套用的階段；nil 保留原階段。
    ///   - completedDuration: 完成後讀取的資產秒數；nil 以最後視訊 PTS 減起點估算。
    private func report(phase: RecordingPhase?, completedDuration: Double? = nil) async {
        guard let id, let url else { return }
        // 錄製中的檔案會持續增長，直接查詢檔案系統，避免沿用 URL 的資源屬性快取。
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = attributes[.size] as? NSNumber, size.int64Value >= 0 else {
                throw error("檔案屬性缺少有效大小。")
            }
            lastKnownBytes = size.int64Value
            if sizeReadError != nil {
                sendlog(message: "[SegmentedRecording] group=\(group) segment=\(number) id=\(id) event=fileSizeReadRecovered bytes=\(lastKnownBytes)")
            }
            sizeReadError = nil
        } catch {
            let failure = error as NSError
            let detail = "domain=\(failure.domain) code=\(failure.code) description=\(failure.localizedDescription) userInfo=\(failure.userInfo)"
            if sizeReadError != detail {
                sendlog(message: "[SegmentedRecording] group=\(group) segment=\(number) id=\(id) phase=\(phase?.rawValue ?? "progress") event=fileSizeReadFailed file=\(url.lastPathComponent) \(detail)")
            }
            sizeReadError = detail
        }
        let bytes = lastKnownBytes
        let sizeWarning = sizeReadError == nil ? "" : " · 大小讀取失敗（目前大小未確認）"
        let duration = completedDuration ?? (lastVideo.isValid ? max(0, lastVideo.seconds - start.seconds) : 0)
        let bitrate = settings.automaticBitrate ? "編碼器自動碼率" : "目標 \(settings.encoding.megabits) Mbps"
        let sourceStart = start.isValid ? start.seconds : nil
        var sourceEnd: Double?
        if lastVideo.isValid { sourceEnd = lastVideo.seconds }
        if audioEnd.isValid { sourceEnd = max(sourceEnd ?? audioEnd.seconds, audioEnd.seconds) }
        // 進度回報不把 sourceEnd 留在記憶體等落盤；只有 phase 轉換時才一次寫入
        // 起點與目前尾端，避免長時間錄影的反覆狀態更新。
        let persistSourceRange = phase != nil
        await library.recordSourceRange(
            id,
            sourceStartPTS: sourceStart,
            sourceEndPTS: persistSourceRange ? sourceEnd : nil,
            sourceAudioStartPTS: persistSourceRange && firstAudio.isValid ? firstAudio.seconds : nil,
            writeToDisk: persistSourceRange)
        var qualityWarning = ""
        if lastVideo.isValid, audioEnd.isValid {
            let tailGap = lastVideo.seconds - audioEnd.seconds
            let videoDrops = dropReasons.filter { $0.key.hasPrefix("video.") }.values.reduce(0, +)
            if tailGap < -2, videoDrops > 0 {
                qualityWarning = String(format: " · 影片尾端比音訊少 %.1f 秒，且有 %d 個寫入端影片丟棄", -tailGap, videoDrops)
            }
        }
        await library.update(id, phase: phase, duration: duration, bytes: bytes,
            message: "可控錄製 · 第 \(number) 段 · \(bitrate) · 寫入端丟棄 \(dropped) 個樣本" + sizeWarning + qualityWarning)
    }
    /// 取消目前寫入並標記中斷，不改動先前已完成的片段。
    /// 取消寫入不保證保留未完成檔案；恢復前仍須確認檔案存在且可播放。
    /// - Parameter failure: 寫入或收尾失敗的原始錯誤，供日誌診斷。
    func failed(_ failure: Error) async {
        writer?.cancelWriting()
        await report(phase: .interrupted)
        // 失敗後仍可能被 router 持有到整場結束；主動釋放 writer 與檔案 URL，
        // 不要讓 AVAssetWriter 的檔案 handle 跟著失敗片段一起留在記憶體。
        writer = nil
        video = nil
        audio = nil
        id = nil
        url = nil
        sendlog(message: "[SegmentedRecording] group=\(group) failed=\(failure)")
    }
}
#endif
