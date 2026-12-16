#if os(iOS) && SCREEN_CAPTURE_KIT_IOS27 && canImport(ScreenCaptureKit) && !targetEnvironment(macCatalyst) && !targetEnvironment(simulator)
import Foundation
import UIKit
@preconcurrency import ScreenCaptureKit
@preconcurrency import AVFoundation
import HaishinKit
import RTMPHaishinKit
import VideoToolbox

@available(iOS 27.0, *)
private struct SelectedCaptureFilter: @unchecked Sendable { let filter: SCContentFilter }

private struct CapturedSample: @unchecked Sendable {
    let buffer: CMSampleBuffer
    let arrival: Double
    let pts: Double
    /// 真正的抓幀／顯示時間，單位為 ProcessInfo.systemUptime 秒數；nil 表示未提供。
    let captureHostTime: Double?
    /// `captureHostTime` 的來源；沒有值時為 `.unknown`。
    let captureTimeSource: VideoFrameCaptureTimeSource

    init(buffer: CMSampleBuffer, arrival: Double, pts: Double,
         captureHostTime: Double? = nil,
         captureTimeSource: VideoFrameCaptureTimeSource = .unknown) {
        self.buffer = buffer
        self.arrival = arrival
        self.pts = pts
        self.captureHostTime = captureHostTime
        self.captureTimeSource = captureTimeSource
    }
}

/// 收尾等待的單次續接；工作完成或逾時只有一方能恢復。
private final class FinishResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}

/// 回呼只交付樣本，消費端各自保序；容量與樣本停留上限由 `CaptureQueuePolicy`
/// 依推流／錄製模式決定，不含消費端/GPU/編碼器。
@available(iOS 27.0, *)
private final class ScreenSamplePump: NSObject, SCStreamOutput, @unchecked Sendable {
    let video: CaptureMailbox<CapturedSample>
    let audio: CaptureMailbox<CapturedSample>
    let mic: CaptureMailbox<CapturedSample>
    let queuePolicy: CaptureQueuePolicy
    let session: String
    private var workers: [Task<Void, Never>] = []
    private var loggedFrameSize = CGSize.zero
    let callbacks = CaptureCallbackDiagnostics()
    let processing: VideoProcessingDiagnostics
    let avLag = AVLagDiagnostics()
    let contentAge = CaptureContentAgeMonitor()
    init(mixer: MediaMixer, session: String, probe: ScreenAudioProbe, rotateLeft: Bool,
         canvas: CGSize? = nil, fills: Bool = false,
         queuePolicy: CaptureQueuePolicy) throws {
        self.session = session
        self.queuePolicy = queuePolicy
        video = CaptureMailbox(budget: queuePolicy.videoBudget, maxDelay: queuePolicy.videoMaxDelay)
        audio = CaptureMailbox(budget: queuePolicy.audioBudget, maxDelay: queuePolicy.audioMaxDelay)
        mic = CaptureMailbox(budget: queuePolicy.audioBudget, maxDelay: queuePolicy.audioMaxDelay)
        let compositor = try ScreenStreamVideoRotator(rotateLeft: rotateLeft, overlay: ScreenOverlayComposer(),
                                                      canvas: canvas, fills: fills)
        processing = compositor.diagnostics
        super.init()
        for (queue, track, isVideo) in [(video, UInt8(0), true), (audio, UInt8(0), false), (mic, UInt8(1), false)] {
            workers.append(Task {
                var rotationFailures = 0
                var sequence: UInt64 = 0
                for await sample in queue.stream() {
                    guard !Task.isCancelled else { break }
                    if isVideo {
                        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                        avLag.recordVideo(arrival: sample.arrival, pts: sample.pts, at: now,
                                          queue: video.summary,
                                          queueOldestAge: video.oldestDelaySeconds)
                        do {
                            let rotated = try compositor.rotate(sample.buffer)
                            let processedAt = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                            avLag.recordVideoProcessed(arrival: sample.arrival, pts: sample.pts,
                                                       at: processedAt, queue: video.summary,
                                                       queueOldestAge: video.oldestDelaySeconds)
                            let trace = VideoFrameTrace(
                                session: session,
                                sequence: sequence,
                                sourcePTS: sample.pts,
                                handedPTS: rotated.presentationTimeStamp.seconds,
                                captureHostTime: sample.captureHostTime,
                                captureTimeSource: sample.captureTimeSource
                            )
                            sequence &+= 1
                            await mixer.append(rotated, track: track, videoTrace: trace)
                        } catch {
                            rotationFailures += 1
                            if rotationFailures == 1 || rotationFailures % 300 == 0 {
                                sendlog(message: "[CaptureVideoRotation] dropped=\(rotationFailures) error=\(error)")
                            }
                        }
                    } else {
                        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                        avLag.recordAudio(arrival: sample.arrival, pts: sample.pts, at: now,
                                          isMic: track == 1)
                        probe.observe(sample.buffer, track: track)
                        await mixer.append(sample.buffer, track: track)
                    }
                }
            })
        }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let arrival = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let pts = sampleBuffer.presentationTimeStamp.seconds
        let track: CaptureCallbackDiagnostics.Track
        switch type {
        case .screen: track = .video
        case .audio: track = .audio
        case .microphone: track = .mic
        @unknown default: track = .unknown
        }
        var outcome = CaptureCallbackDiagnostics.Outcome.invalid
        var frameState: String?
        // defer 覆蓋每個提早返回；入口計數與 mailbox 接受量是不同層次。
        defer {
            callbacks.record(track: track, outcome: outcome, state: frameState,
                             arrival: arrival, pts: pts)
        }
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        outcome = .notReady
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        outcome = .offered
        let baseSample = CapturedSample(buffer: sampleBuffer, arrival: arrival, pts: pts)
        switch type {
        case .screen:
            outcome = .missingStatus
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int else { return }
            switch SCFrameStatus(rawValue: raw) {
            case .complete: frameState = "complete"
            case .idle: frameState = "idle"
            case .blank: frameState = "blank"
            case .suspended: frameState = "suspended"
            case .started: frameState = "started"
            case .stopped: frameState = "stopped"
            default: frameState = "unknown"
            }
            outcome = .nonComplete
            guard SCFrameStatus(rawValue: raw) == .complete else { return }
            outcome = .missingImage
            guard let image = sampleBuffer.imageBuffer else { return }
            outcome = .offered
            // displayTime 是 window server 的 mach absolute time；先轉成 host clock，
            // 再換算到 ProcessInfo.systemUptime，才能與 MediaMixer 的 arrival 比較。
            let captureHostTime: Double? = (attachments.first?[.displayTime] as? NSNumber).flatMap { value in
                let hostSeconds = CMTimeGetSeconds(CMClockMakeHostTimeFromSystemUnits(value.uint64Value))
                guard hostSeconds.isFinite, 0 < hostSeconds else { return nil }
                return hostSeconds + (ProcessInfo.processInfo.systemUptime - arrival)
            }
            let sample = CapturedSample(buffer: sampleBuffer, arrival: arrival, pts: pts,
                                        captureHostTime: captureHostTime,
                                        captureTimeSource: captureHostTime == nil ? .unknown : .displayTime)
            let now = ProcessInfo.processInfo.systemUptime
            let age = captureHostTime.map { max(0, now - $0) }
            let decision = contentAge.evaluate(age: age, now: now)
            if let event = decision.event {
                sendlog(message: "[CaptureAge] session=\(session) \(event)")
            }
            if decision.drop {
                outcome = .stale
                return
            }
            let frameSize = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
            if frameSize != loggedFrameSize {
                loggedFrameSize = frameSize
                sendlog(message: "[CaptureFrame] size=\(Int(frameSize.width))x\(Int(frameSize.height))")
            }
            video.offer(sample, bytes: CVPixelBufferGetDataSize(image))
        case .audio: audio.offer(baseSample, bytes: CMSampleBufferGetTotalSampleSize(sampleBuffer))
        case .microphone: mic.offer(baseSample, bytes: CMSampleBufferGetTotalSampleSize(sampleBuffer))
        @unknown default: outcome = .unknownType
        }
    }
    func finish() async {
        // 擷取停止後排空已接受的尾端樣本，避免清理階段額外截斷音訊。
        video.finish(discardPending: false)
        audio.finish(discardPending: false)
        mic.finish(discardPending: false)
        for worker in workers { await worker.value }
        workers.removeAll()
    }
}

@available(iOS 27.0, *)
@MainActor final class ScreenCaptureSource: NSObject, CaptureDriver,
    SCContentSharingPickerObserver, SCStreamDelegate {

    /// 來源URL
    private let url: String
    /// 來源Key
    private let key: String
    private let update: @MainActor (CapturePhase, String?) -> Void
    private var state = CaptureSessionState()
    private let mode: CaptureWorkMode
    private let recordingPolicy: RecordingOrientationPolicy
    /// 與 session 分開的物件識別；停止清空 session 後仍可核對實際釋放。
    private let lifetimeID = UUID()



    deinit {
        sendlog(message: "[CaptureLifetime] source=\(lifetimeID) event=deinit")
    }

    private let publishingChanged: @MainActor (Bool, String?) -> Void
    private var pipeline: CaptureMediaPipeline?
    private let directRecordingEnabled = (userDefaults ?? .standard).bool(forKey: "directRecordingEnabled")
    private var recordingSink: SegmentedRecordingSink?
    private var directRecordingFailed = false
    private var mediaPrepared = false
    private var volumeUpdates: Task<Void, Never>?
    private var hasRecording: Bool {
        (recording != nil && recording?.terminal == false) || (mediaPrepared && recordingSink != nil && !directRecordingFailed)
    }
    private var audioProbe: ScreenAudioProbe?
    private var streamDiagnosticsProbe: StreamDiagnosticsProbe?
    /// 每軌已記錄到的 gap 事件序號；避免同一個缺口每 5 秒重複寫 log。
    private var lastAudioGapSequence: [UInt8: UInt64] = [:]
    private var telemetry = CaptureStreamTelemetry()
    private let telemetryChanged: @MainActor (CaptureStreamTelemetry) -> Void
    private var recording: ScreenRecordingSession?
    private var recordingOrientation: ScreenRecordingOrientationObserver?
    private var publishingTask: Task<Void, Never>?
    private var streamingViable = false
    private var startupStage = "idle"
    private var publishingStage = "idle"
    private var cleaningPublishing = false
    private var connection: RTMPConnection?
    private var output: RTMPStream?
    private var capture: SCStream?
    private var pump: ScreenSamplePump?
    private var operation: Task<Void, Never>?
    private var diagnostics: Task<Void, Never>?
    private var serverStatusTask: Task<Void, Never>?
    /// 連線中斷後的重連觀察；超過期限仍未回到發布就標記失敗，避免 UI 停在直播中。
    private var transportWatchdogTask: Task<Void, Never>?
    private var ownsAudioSession = false
    private var previousIdleTimerDisabled: Bool?
    private var audioObservers: [NSObjectProtocol] = []
    private var priorCategory: AVAudioSession.Category?
    private var priorMode: AVAudioSession.Mode?
    private var priorOptions: AVAudioSession.CategoryOptions = []
    private let sampleQueue = DispatchQueue(label: "capture.screencapturekit.samples", qos: .userInitiated)
    init(url: String, key: String, mode: CaptureWorkMode,
         publishingChanged: @escaping @MainActor (Bool, String?) -> Void,
         telemetryChanged: @escaping @MainActor (CaptureStreamTelemetry) -> Void,
         update: @escaping @MainActor (CapturePhase, String?) -> Void) {
        self.url = url; self.key = key; self.mode = mode
        recordingPolicy = RecordingOrientationPolicy(rawValue: userDefaults?.string(forKey: "recordingOrientationPolicy") ?? "") ?? .automatic
        self.publishingChanged = publishingChanged; self.update = update
        self.telemetryChanged = telemetryChanged
        super.init()
        sendlog(message: "[CaptureLifetime] source=\(lifetimeID) event=init")
    }

    func present() {
        guard state.begin() != nil else { return }
        startupStage = "picker.present"
        let picker = SCContentSharingPicker.shared
        var settings = SCContentSharingPickerConfiguration()
        settings.showsMicrophoneControl = true
        picker.defaultConfiguration = settings
        picker.add(self); picker.isActive = true; picker.present()
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor [weak self] in
            guard let self, self.state.phase == .selecting else { return }
            await self.finish(message: nil, reason: "pickerCancelled")
        }
    }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        let code = (error as NSError).code
        Task { @MainActor [weak self] in
            self?.logFailure(error, stage: "picker.present")
            await self?.finish(message: "無法開啟畫面分享選擇器（錯誤碼 \(code)）。")
        }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        let selection = SelectedCaptureFilter(filter: filter)
        Task { @MainActor [weak self] in self?.selected(selection.filter) }
    }
    /// 接收使用者選取的分享內容，建立可取消的啟動工作並統一處理啟動失敗。
    /// 已在擷取時變更選擇會結束本次工作，要求重新開始以套用新內容。
    /// - Parameter filter: 系統分享選擇器提供的擷取內容與麥克風選項。
    private func selected(_ filter: SCContentFilter) {
        if state.phase == .streaming {
            Task { await finish(message: "分享選項已變更，請重新開始擷取以套用新選擇。", reason: "pickerSelectionChanged") }
            return
        }
        guard let token = state.id, state.transition(.starting, for: token) else { return }
        update(.starting, nil)
        operation = Task { [self] in
            do { try await start(filter: filter, token: token) }
            catch is CancellationError {
                if state.phase != .stopping { Task { await self.finish(message: nil) } }
            }
            catch {
                logFailure(error, stage: startupStage)
                let code = (error as NSError).code
                Task { await self.finish(message: "啟動擷取失敗（錯誤碼 \(code)），請檢查授權與擷取設定。") }
            }
        }
    }
    /// 準備音訊、SCStream 與所選模式的錄製／推流管線，啟動擷取及診斷回報。
    /// RTMP 連線由獨立 publishingTask 執行，因此本函式完成不表示推流成功。
    /// - Parameters:
    ///   - filter: 本次分享內容與麥克風選項。
    ///   - token: 本次擷取識別碼，用於狀態轉移與日誌關聯。
    /// - Throws: 無法繼續擷取的初始化錯誤、系統啟動錯誤或工作取消。
    ///   呼叫端負責呼叫 finish(message:) 收回已建立的資源。
    private func start(filter: SCContentFilter, token: UUID) async throws {
        StreamLogReceiver.install()
        let defaults = userDefaults ?? .standard
        let od = CGSize(width: defaults.integer(forKey: "odstW"),
                        height: defaults.integer(forKey: "odstH"))
        let ad = CGSize(width: defaults.integer(forKey: "dstW"),
                        height: defaults.integer(forKey: "dstH"))
        let rotateLeft = defaults.object(forKey: "screenStreamRotateLeft") as? Bool ?? true
        let policy = StreamFramePolicy.current
        let recordingSettings = DirectRecordingSettings(defaults: defaults)
        let usesRecordingCanvas = mode.wantsRecording && directRecordingEnabled
        let fixedCanvas = usesRecordingCanvas ? recordingSettings.canvas : policy.fixedCanvas
        let geometry = CaptureStreamGeometry.resolve(
            output: od,
            intermediate: ad,
            source: nil,
            rotation: CaptureStreamRotation(rotateLeft: rotateLeft),
            fixedCanvas: fixedCanvas,
            fallback: CGSize(width: 1920, height: 1080),
            fillsCanvas: !usesRecordingCanvas && policy.fillsCanvas)
        CaptureAudioOwnership.shared.begin()
        // displayTime 以 host clock 表示；記錄一次與 systemUptime 的差，供內容年齡換算核對。
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let uptimeNow = ProcessInfo.processInfo.systemUptime
        sendlog(message: "[CaptureClock] session=\(token) hostMinusUptime=\(hostNow - uptimeNow) clockComparison=unverified")
        observeAudioSession(token: token)
        logAudioSession("capture.begin")
        if filter.isMicrophoneEnabled {
            let session = AVAudioSession.sharedInstance()
            priorCategory = session.category; priorMode = session.mode; priorOptions = session.categoryOptions
            ownsAudioSession = true
            startupStage = "audioSession.configure"
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            logAudioSession("capture.audioActivated")
        }
        let config = SCStreamConfiguration()
        // 共用幾何：旋轉只轉置擷取緩衝，最終 encoder／overlay 畫布維持 OD 或政策畫布。
        config.width = Int(geometry.captureBufferSize.width)
        config.height = Int(geometry.captureBufferSize.height)
        config.capturesAudio = true
        // 以下皆為 macOS/macCatalyst 專用（iOS 標記為不可用），iOS 一概不設定：
        // pixelFormat / minimumFrameInterval / queueDepth / captureMicrophone /
        // scalesToFit / preservesAspectRatio。iOS 使用系統預設值；麥克風改由
        // SCContentSharingPickerConfiguration.showsMicrophoneControl 控制。
        let source = SCStream(filter: filter, configuration: config, delegate: self)
        capture = source
        streamingViable = mode.wantsStreaming
        if mode.wantsRecording && !directRecordingEnabled {
            do {
                startupStage = "recording.attach"
                let observer = ScreenRecordingOrientationObserver()
                recordingOrientation = observer
                try source.addStreamOutput(observer, type: .screen, sampleHandlerQueue: sampleQueue)
                let recording = try ScreenRecordingSession(orientation: observer.timeline, policy: recordingPolicy) { [weak self] message in
                    guard let self, self.state.phase != .stopping else { return }
                    if let capture = self.capture { self.recording?.detach(from: capture) }
                    self.update(self.state.phase, message)
                    if !self.streamingViable { Task { await self.finish(message: message) } }
                }
                self.recording = recording
                try recording.attach(to: source)
            } catch {
                logFailure(error, stage: "recording.attach")
                guard mode.wantsStreaming else { throw error }
                update(.starting, "本地錄製無法啟動；將繼續嘗試推流。")
            }
        }
        if mode.wantsStreaming || (mode.wantsRecording && directRecordingEnabled) {
            startupStage = "pipeline.prepare"
            do {
                try await prepareMediaPipeline(source: source, filter: filter, geometry: geometry, session: token.uuidString)
                if mode.wantsStreaming { try await preparePublishing(size: geometry.encoderSize) }
            }
            catch is CancellationError { throw CancellationError() }
            catch {
                logFailure(error, stage: startupStage)
                streamingViable = false
                await stopPublishing()
                guard hasRecording else { throw error }
                update(.starting, "推流管線無法建立；將繼續本地錄製。")
            }
        }
        try Task.checkCancellation()
        startupStage = "capture.start"
        try await source.startCapture()
        startupStage = "capture.running"
        try Task.checkCancellation()
        guard state.transition(.streaming, for: token) else { throw CancellationError() }
        update(.streaming, nil)
        beginIdleTimerAssertion()
        if streamingViable {
            publishingTask = Task { [self] in
                do { try await startPublishing() }
                catch is CancellationError { }
                catch {
                    logFailure(error, stage: publishingStage)
                    let stage = publishingStage
                    publishingStage = "failed"
                    let code = (error as NSError).code
                    // 清理工作另開 Task，避免等待自己。
                    Task { await self.publishingFailed("推流啟動失敗（\(stage)，錯誤碼 \(code)），詳細原因請查看日誌。") }
                }
            }
        }
        // 診斷回報起點：擷取啟動成功後立即取樣，每輪完成再等待 5 秒。
        // 此工作由擷取生命週期持有，finish() 會取消並等待結束；
        // RTMP 失敗但本地可控錄製繼續時，仍能回報 Mixer 資料。
        diagnostics = Task { [weak self] in
            var sampleCount = 0
            var sendProgress = CaptureSendProgress()
            AVLagModel.shared.begin(session: token.uuidString)
            if let sink = recordingSink {
                AVLagModel.shared.bindRecording(group: sink.group, startedAt: sink.startedAt)
            }
            while !Task.isCancelled {
                guard let self else { return }
                let queues = self.pump.map { "video{\($0.video.summary)} audio{\($0.audio.summary)} mic{\($0.mic.summary)}" } ?? "sampleQueues=none"
                // UI 仍每 5 秒更新；日誌在啟動 60 秒後降為 15／30 秒，異常由事件日誌負責。
                let sourceLog = sampleCount < 12 || sampleCount % 3 == 0
                let detailedLog = sampleCount < 12 || sampleCount % 6 == 0
                if sourceLog {
                    sendlog(message: "[CaptureSource] backend=screenCaptureKit session=\(token) mode=\(self.mode.rawValue) capturePhase=\(self.state.phase.rawValue) publishPhase=\(self.publishingStage) \(queues)")
                }
                if let connection = self.connection, let transport = await connection.transportDiagnostics() {
                    guard !Task.isCancelled, self.state.id == token else { return }
                    let summary = sendProgress.sample(generation: transport.generation, completed: transport.completedBytes,
                        queued: transport.queuedBytes, failed: transport.failedBatches, now: ProcessInfo.processInfo.systemUptime)
                    if detailedLog || summary.changed {
                        sendlog(message: "[CaptureSendProgress] session=\(token) \(summary.text) peerACK=unavailable serverDecode=unknown")
                    }
                }
                if let observer = self.recordingOrientation {
                    sendlog(message: "[RecordingFrame] session=\(token) \(observer.frameSummary(now: CMClockGetTime(CMClockGetHostTimeClock()).seconds))")
                }
                if let sink = self.recordingSink, detailedLog { sendlog(message: "[SegmentedRecordingQueue] \(sink.summary)") }
                let processingLoad = self.pump?.processing.sampleLoad()
                if let load = processingLoad, detailedLog {
                    sendlog(message: "[CaptureVideoProcessingLoad] session=\(token) intervalSeconds=\(load.intervalSeconds) busySeconds=\(load.busySeconds) workerBusyPercent=\(load.busyPercent) inFlight=\(load.inFlight)")
                }
                if let pump = self.pump, detailedLog {
                    sendlog(message: "[CaptureVideoProcessing] session=\(token) schema=1 \(pump.processing.summary)")
                    sendlog(message: "[CaptureCallbacks] session=\(token) schema=1 clockComparison=unverified \(pump.callbacks.summary(now: CMClockGetTime(CMClockGetHostTimeClock()).seconds))")
                    sendlog(message: "[CaptureAge] session=\(token) \(pump.contentAge.summary)")
                }
                if let av = self.pump?.avLag.snapshot(
                    session: token.uuidString,
                    now: CMClockGetTime(CMClockGetHostTimeClock()).seconds) {
                    AVLagModel.shared.record(av)
                    let shouldLog = sampleCount < 12 || sampleCount % 2 == 0
                        || (av.videoContentAge ?? 0) >= 1 || (av.videoIdleAge ?? 0) >= 2
                        || av.contentAgeJump != nil
                    if shouldLog {
                        sendlog(message: "[AVLag] session=\(token) \(av.logLine)")
                    }
                }
                self.telemetry.sourceQueues = queues
                self.telemetry.pipelineSampledAt = Date()
                sampleCount += 1
                if sampleCount % 6 == 1 { self.logResources(stage: "sampling") }
                var audioTrackDetails: [StreamDiagnosticsSnapshot.AudioTrackDiagnostics]?
                if let mixer = self.pipeline?.mixer {
                    let health = await mixer.audioPipelineDiagnostics()
                    guard !Task.isCancelled else { return }
                    for track in health.tracks {
                        let previousSequence = lastAudioGapSequence[track.trackId] ?? 0
                        for event in track.gapEvents where event.sequence > previousSequence {
                            sendlog(message: "[CaptureAudioGap] session=\(token) track=\(track.trackId) sequence=\(event.sequence) previousPTS=\(event.previousPTS) currentPTS=\(event.currentPTS) gapSamples=\(event.gapSamples) mode=\(event.mode) bufferedBefore=\(event.bufferedBefore) bufferedAfter=\(event.bufferedAfter) dropped=\(event.droppedSamples)")
                        }
                        if let last = track.gapEvents.last?.sequence {
                            lastAudioGapSequence[track.trackId] = max(previousSequence, last)
                        }
                    }
                    let tracks = health.tracks.map {
                        "track=\($0.trackId) rms=\($0.outputChannelRMS) converted=\($0.outputFrames) noData=\($0.resampleNoDataCount) buffered=\($0.ringBufferCounts) overflow=\($0.overflowDroppedSamples) gap=\($0.skipInsertedSamples) zeroFill=\($0.gapZeroFillCount) rebase=\($0.gapRebaseCount) alignDrop=\($0.alignDroppedSamples) alignInsert=\($0.alignInsertedSamples) alignFire=\($0.alignFireCount) alignDiff=\($0.lastAlignDiff)"
                    }.joined(separator: " | ")
                    self.telemetry.mixerAudio = "mixed=\(health.mixerOutputFrames) ready=\(health.mixerReady) channels=\(health.outputChannels) \(self.audioProbe?.summary() ?? "probe=none")"
                    audioTrackDetails = StreamDiagnosticsSnapshot.audioTrackDiagnostics(
                        from: health.tracks)
                    if detailedLog {
                        sendlog(message: "[CaptureAudioPipeline] session=\(token) mixed=\(health.mixerOutputFrames) ready=\(health.mixerReady) error=\(health.lastError ?? "none") channels=\(health.outputChannels) rms=\(health.outputChannelRMS) \(self.audioProbe?.summary() ?? "probe=none") \(tracks)")
                    }
                }
                if let probe = self.streamDiagnosticsProbe {
                    var snapshot: StreamDiagnosticsSnapshot
                    if let stream = self.output, let connection = self.connection {
                        // 組合 Mixer 實測、實際壓縮格式與 RTMP 傳輸快照。
                        snapshot = await probe.snapshot(source: "ScreenCaptureKit", stream: stream, connection: connection)
                    } else {
                        // 純本地可控錄製只有 Mixer，不能補出不存在的 RTMP 指標。
                        snapshot = probe.mixerSnapshot(source: "ScreenCaptureKit", phase: self.state.phase.rawValue)
                    }
                    guard !Task.isCancelled else { return }
                    // 實際回報設備頁的入口：同程序直接更新共用 Model。
                    // ReplayKit 則經 Socket 解碼後呼叫同一個 record()。
                    snapshot.videoProcessing = self.pump?.processing.summary
                    snapshot.videoProcessingLoad = processingLoad
                    snapshot.audioTracks = audioTrackDetails
                    StreamDiagnosticsModel.shared.record(snapshot)
                }
                guard !Task.isCancelled else { return }
                // 另一條摘要回報：更新 CaptureCoordinator 的擷取／連線狀態，
                // 與上方供格式明細、影音速率圖表使用的 Model 分開。
                self.telemetryChanged(self.telemetry)
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            }
        }
    }
    /// Mixer 由擷取生命週期持有，RTMP 斷線不影響本地可控錄製。
    /// 建立取樣佇列、診斷探針與可選錄製輸出，並啟動即時音量同步工作。
    /// - Parameters:
    ///   - source: 要掛載影音取樣接收器的 SCStream。
    ///   - filter: 用於判斷是否掛載麥克風輸入。
    ///   - session: 擕取識別；寫入 VideoFrameTrace，供 ContentSyncAudit 配對。
    /// - Throws: 取樣處理器建立或系統輸出掛載失敗。
    private func prepareMediaPipeline(source: SCStream, filter: SCContentFilter,
                                      geometry: CaptureStreamGeometry, session: String) async throws {
        let defaults = userDefaults ?? .standard
        let pipeline = CaptureMediaPipeline()
        self.pipeline = pipeline
        // 掛載僅讓 Probe 接收 Mixer 回呼並累計資料，不會自行更新 UI。
        // 設備頁回報由上方 diagnostics Task 定期組合快照，再呼叫 record()。
        let diagnosticsProbe = StreamDiagnosticsProbe()
        streamDiagnosticsProbe = diagnosticsProbe
        await pipeline.mixer.addOutput(diagnosticsProbe)
        let audioSampleRate = StreamAudioSampleRate.load(from: defaults).sampleRate
        let audioChannels = StreamAudioChannels.load(from: defaults).channels
        let initialMicVolume = Self.volume(defaults, key: "micVolume")
        var mixing = CaptureMediaPipeline.audioSettings(
            from: await pipeline.mixer.audioMixerSettings,
            microphone: filter.isMicrophoneEnabled,
            preference: .appTrack,
            outputSampleRate: audioSampleRate,
            outputChannels: audioChannels,
            microphoneVolume: initialMicVolume)
        let aecEngine = AudioEchoCancellationPolicy.resolve(
            path: .screenCaptureKit,
            useOriginalAudio: false,
            echoCancellationEnabled: defaults.bool(forKey: "enableEchoFix"))
        // SCK 目前沒有 ReplayKit AudioEngine／mixer AEC 管線，明確關閉避免沿用舊值。
        mixing.isEchoCancellationEnabled = aecEngine == .haishinKitMixer
        let echoRequested = defaults.bool(forKey: "enableEchoFix")
        sendlog(message: "[AudioAEC] path=screenCaptureKit requested=\(echoRequested) engine=\(aecEngine.rawValue)")
        mixing.tracks[0]?.volume = Self.volume(defaults, key: "appVolume")
        mixing.tracks[1]?.volume = initialMicVolume
        sendlog(message: "[CaptureAudioSettings] session=\(session) streaming=\(mode.wantsStreaming) recording=\(mode.wantsRecording) appVolume=\(mixing.tracks[0]?.volume ?? 0) micVolume=\(mixing.tracks[1]?.volume ?? 0) mainTrack=\(mixing.mainTrack) outputFormatTrack=\(mixing.outputFormatTrack) sampleRate=\(audioSampleRate) channels=\(audioChannels) aec=\(mixing.isEchoCancellationEnabled) aecReference=\(mixing.echoCancellationReferenceTrack)")
        await pipeline.mixer.setAudioMixerSettings(mixing)
        var videoMixing = await pipeline.mixer.videoMixerSettings
        videoMixing.mode = .passthrough
        await pipeline.mixer.setVideoMixerSettings(videoMixing)
        let probe = ScreenAudioProbe(session: state.id?.uuidString ?? "none")
        LiveVolumeModel.shared.beginCapture(state.id?.uuidString ?? "none")
        audioProbe = probe
        await pipeline.mixer.addOutput(probe)
        if mode.wantsRecording && directRecordingEnabled {
            let sink = SegmentedRecordingSink(settings: DirectRecordingSettings(defaults: defaults), library: RecordingLibrary.shared) { [weak self] message in
                guard let self else { return }
                self.directRecordingFailed = true
                self.update(self.state.phase, message)
                if !self.streamingViable { Task { await self.finish(message: message) } }
            }
            recordingSink = sink
            await pipeline.mixer.addOutput(sink)
        }
        await pipeline.mixer.startRunning()
        let policy = StreamFramePolicy.current
        let recordingSettings = DirectRecordingSettings(defaults: defaults)
        let usesRecordingCanvas = mode.wantsRecording && directRecordingEnabled
        let canvas = geometry.rotatorCanvas
        let fills = usesRecordingCanvas ? recordingSettings.fillsCanvas : policy.fillsCanvas
        sendlog(message: "[CaptureCanvas] recording=\(usesRecordingCanvas) canvas=\(canvas.width)x\(canvas.height) intermediate=\(String(describing: geometry.intermediateSize)) fills=\(fills) orientation=\(geometry.orientation) overlayCoordinates=canvas")
        let queuePolicy = CaptureQueuePolicy.make(streaming: mode.wantsStreaming,
                                                  recording: mode.wantsRecording)
        sendlog(message: "[CaptureQueuePolicy] streaming=\(mode.wantsStreaming) recording=\(mode.wantsRecording) \(queuePolicy.summary)")
        let pump = try ScreenSamplePump(mixer: pipeline.mixer, session: session, probe: probe,
            rotateLeft: geometry.rotation == .left,
            canvas: canvas, fills: fills, queuePolicy: queuePolicy)
        self.pump = pump
        try source.addStreamOutput(pump, type: .screen, sampleHandlerQueue: sampleQueue)
        try source.addStreamOutput(pump, type: .audio, sampleHandlerQueue: sampleQueue)
        if filter.isMicrophoneEnabled { try source.addStreamOutput(pump, type: .microphone, sampleHandlerQueue: sampleQueue) }
        mediaPrepared = true
        // 同程序設定以低頻率合併讀取，不依賴僅傳給擴展的 Darwin 通知。
        let volumeSession = state.id?.uuidString ?? "none"
        volumeUpdates = Task { [weak self] in
            var previous: [Float] = []
            while !Task.isCancelled {
                guard let self, let mixer = self.pipeline?.mixer else { return }
                let control = AudioControlSettings(defaults: defaults)
                let values = [control.app, control.mic]
                if values != previous {
                    var settings = await mixer.audioMixerSettings
                    guard !Task.isCancelled else { return }
                    settings.tracks[0]?.volume = values[0]
                    settings.tracks[1]?.volume = values[1]
                    // SCK 以 App 軌推進時鐘；mic 只作為輸入軌。mic 音量變更
                    // 不再把時鐘切回 mic，避免 App 音訊被非 main 軌對齊吃掉。
                    if settings.tracks[0] != nil {
                        settings.mainTrack = 0
                    }
                    await mixer.setAudioMixerSettings(settings)
                    guard !Task.isCancelled else { return }
                    let applied = await mixer.audioMixerSettings
                    LiveVolumeModel.shared.reportAppliedGains(volumeSession, app: settings.tracks[0]?.volume ?? values[0],
                                                              mic: settings.tracks[1]?.volume)
                    previous = values
                    sendlog(message: "[CaptureAudioSettings] appVolume=\(values[0]) micVolume=\(values[1]) mainTrack=\(applied.mainTrack) appliedApp=\(applied.tracks[0]?.volume ?? -1) appliedMic=\(applied.tracks[1]?.volume ?? -1) live=true")
                }
                do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            }
        }
    }
    /// 初始音量與即時同步使用相同設定模型，避免合法範圍不一致。
    private static func volume(_ defaults: UserDefaults, key: String) -> Float {
        let settings = AudioControlSettings(defaults: defaults)
        return key == "appVolume" ? settings.app : settings.mic
    }
    /// 建立 RTMP 連線物件、編碼設定與日誌回呼，將串流掛到既有 Mixer。
    /// 此步驟尚未連線；實際 connect／publish 由 startPublishing() 執行。
    /// - Parameter size: 未指定固定畫布時採用的尺寸。
    /// - Throws: Mixer 不存在或編碼設定套用失敗；已建立資源由外層清理。
    private func preparePublishing(size: CGSize) async throws {
        let defaults = userDefaults ?? .standard
        guard let pipeline else { throw CancellationError() }
        let useEnhancedRTMP = defaults.object(forKey: "useEnhancedRTMP") as? Bool ?? true
        let conn = RTMPConnection(useEnhancedRTMP: useEnhancedRTMP, minimumLogLevel: .debug)
        let stream = RTMPStream(connection: conn)
        await stream.setVideoGapCompressionLimit(VideoGapClampSettings.limit(from: defaults))
        connection = conn; output = stream
        let logSession = state.id?.uuidString ?? "none"
        let logSecrets = [url, key]
        let logDetailed = defaults.bool(forKey: "enableRTMPLog")
        serverStatusTask?.cancel()
        // 此連線由本來源直接建立，未交給 RTMPSession；只在此處持有 status 訂閱。
        serverStatusTask = Task { [weak self] in
            for await status in await conn.status {
                guard !Task.isCancelled, let self, self.state.id?.uuidString == logSession else { return }
                let detail = CaptureErrorDiagnostics.sanitize(
                    "code=\(status.code) level=\(status.level) description=\(status.description)", secrets: logSecrets)
                sendlog(message: "[CaptureServerStatus] session=\(logSession) \(detail)")
                if status.code == RTMPConnection.Code.connectClosed.rawValue
                    || status.code == RTMPConnection.Code.connectFailed.rawValue {
                    self.handleTransportLoss(reason: "status=\(status.code)")
                }
            }
        }
        await conn.setOnLog { [weak self] event in
            if StreamLogPolicy.transport(event.level, always: event.always,
                                         detailed: logDetailed,
                                         message: event.message + " " + (event.detail ?? "")) {
                let detail = StreamLogPolicy.sanitize(event.message + " " + (event.detail ?? ""), secrets: logSecrets)
                StreamLogReceiver.shared.enqueue(title: "HaishinKit",
                    message: "[CaptureTransport] session=\(logSession) level=\(event.level) \(detail)")
            }
            // telemetry 不經寫檔篩選；關閉詳細日誌仍維持設備資訊與發布狀態更新。
            Task { @MainActor [weak self] in
                guard let self, self.state.id?.uuidString == logSession,
                      self.state.phase != .stopping, self.state.phase != .idle else { return }
                self.telemetry.consume(message: event.message, detail: event.detail, now: event.timestamp)
                // recvLoopEnded／serverClose 會先關閉底層連線；Close 流程可能卡在 drain，
                // status 不一定及時送出，所以在事件層先更新 UI 與重連狀態。
                if event.message.contains("reason=recvLoopEnded")
                    || event.message.contains("reason=recvLoopError")
                    || event.message.contains("reason=serverClose") {
                    self.handleTransportLoss(reason: event.message)
                }
                // 重連成功只代表恢復發布流程；收到本次的新輸出才恢復直播狀態。
                if self.publishingStage == "rtmp.publish",
                   event.message == "publish throughput",
                   event.timestamp >= self.telemetry.stageStartedAt,
                   self.telemetry.stage == "published" {
                    self.publishingStage = "published"
                    self.publishingChanged(true, nil)
                    self.logStage()
                }
                self.telemetryChanged(self.telemetry)
            }
        }
        try Task.checkCancellation()
        var video = await stream.videoSettings
        // 編碼畫布沿用與 ReplayKit 相同的慣例：RTMP 直接用 (odstW, odstH)，不在此轉置
        //（ReplayKit SampleHandler 的 encoderW/H = ODWidth/ODHeight）。SC 擷取緩衝的寬高
        // 本身與設定是轉置的，旋轉後剛好對上這個畫布；先前在此再交換會讓輸出變成 1080×1920（直的）。
        // 輸出畫布政策：預設 16:9（含黑邊）；native 沿用來源尺寸。
        // 幾何已在 start() 解析；policy／錄影畫布／OD 的優先順序不再在此重算。
        video.videoSize = size
        video.bitRate = max(100_000, defaults.object(forKey: "bitRate") as? Int ?? StreamBitrateDefaults.defaultVideoBitrate)
        let keyFramePolicy = KeyFrameIntervalPolicy.resolve(
            rawValue: defaults.object(forKey: "KeyFrameInterval") as? Int ?? 2)
        video.maxKeyFrameIntervalDuration = keyFramePolicy.duration
        video.allowFrameReordering = false
        video.isLowLatencyRateControlEnabled = defaults.bool(forKey: "isLowLatencyRateControlEnabled")
        // ScreenStreamVideoRotator 已依輸出畫布做 letterbox／fill，encoder 不再二次縮放。
        video.scalingMode = .normal
        video.expectedFrameRate = 60
        video.profileLevel = H264EncodingProfile.resolve(defaults.string(forKey: "h264level") ?? "AutoHigh")
        let useCAVLC = defaults.object(forKey: "h264useCAVLC") as? Bool ?? false
        let vtSpeedPriority = defaults.object(forKey: "vtSpeedPriority") as? Bool
            ?? (defaults.bool(forKey: "h264useCAVLC"))
        // 與 ReplayKit 相同：Baseline 必須使用 CAVLC；CAVLC 與 VT 速度策略分開。
        video.h264EntropyMode = (useCAVLC || video.profileLevel.contains("Baseline")) ? "cavlc" : nil
        video.adaptiveFrameThrottle = vtSpeedPriority
        video.prioritizeEncodingSpeedOverQuality = vtSpeedPriority
        let bufferPolicy = VideoBufferPolicy.resolve(
            rawValue: defaults.object(forKey: "BufferCount") as? Int ?? -1)
        video.maxFrameDelayCount = bufferPolicy.maxFrameDelayCount
        switch defaults.integer(forKey: "BitRateMode") {
        case 1: video.bitRateMode = .constant
        case 2: video.bitRateMode = .variable
        default: video.bitRateMode = .average
        }
        startupStage = "pipeline.videoSettings"
        try await stream.setVideoSettings(video)
        await stream.setVideoInputBufferCounts(bufferPolicy.rawValue)
        let inputBuffer = VideoInputBufferSettings.load(from: defaults, source: .screenCaptureKit)
        await stream.setVideoInputBufferLimits(bytes: inputBuffer.budgetBytes,
                                              duration: inputBuffer.duration)
        await stream.setBitRateStrategy(StreamVideoAdaptiveBitRateStrategy(mamimumVideoBitrate: video.bitRate))
        await conn.setReconnectEnabled(true)
        let reconnectSession = state.id
        await conn.setOnReconnectStateChanged { [weak self] reconnect in
            await self?.handleReconnect(reconnect, session: reconnectSession)
        }
        var audio = await stream.audioSettings
        let audioBitrate = StreamAudioBitrate.load(from: defaults)
        audio.bitRate = audioBitrate.resolve(recommended: AudioCodecSettings.recommendedRtmpBitrate)
        audio.format = AudioCodecSettings.recommendedRtmpFormat
        startupStage = "pipeline.audioSettings"
        try await stream.setAudioSettings(audio)
        telemetry.targetBitrate = audio.bitRate
        await pipeline.mixer.addOutput(stream)
    }
    /// 連線中斷時先更新 UI 與 telemetry，不等待可能卡住的 Close 流程。
    /// 重連成功仍要等新的 publish throughput 才回到直播中；逾時則標記失敗。
    private func handleTransportLoss(reason: String) {
        guard state.phase == .streaming, !cleaningPublishing else { return }
        guard publishingStage == "published" || publishingStage == "rtmp.publish" else { return }
        publishingStage = "reconnect"
        telemetry.stage = "reconnect"
        telemetry.stageStartedAt = Date()
        telemetryChanged(telemetry)
        publishingChanged(false, "ScreenCaptureKit 連線中斷，重連中")
        sendlog(message: "[CaptureSource] session=\(state.id?.uuidString ?? "none") transportLost reason=\(reason)")
        let session = state.id
        transportWatchdogTask?.cancel()
        transportWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled, let self, self.state.id == session,
                  self.publishingStage == "reconnect" else { return }
            await self.publishingFailed("ScreenCaptureKit 連線中斷，重連逾時。")
        }
    }

    /// 同步重連生命週期；忽略舊工作與停止期間的回呼，避免收尾後重新顯示直播中。
    /// - Parameters:
    ///   - reconnect: 底層重試進度；成功仍需等待新的輸出摘要。
    ///   - session: 安裝回呼時的擷取識別碼。
    private func handleReconnect(_ reconnect: RTMPConnection.ReconnectState, session: UUID?) async {
        guard session == state.id, session != nil,
              state.phase != .idle, state.phase != .stopping, !cleaningPublishing else { return }
        switch reconnect {
        case .started, .failed:
            publishingStage = "reconnect"
            publishingChanged(false, "ScreenCaptureKit 網路重連中")
        case .succeeded:
            transportWatchdogTask?.cancel()
            transportWatchdogTask = nil
            publishingStage = "rtmp.publish"
        case .exhausted:
            await publishingFailed("網路重連次數已達上限，推流已停止。")
            return
        }
        telemetry.audioPackets = nil
        telemetry.sampledAt = nil
        logStage()
    }
    /// 依序連接 RTMP 服務器並發布串流，成功後才通知上層正在推流。
    /// - Throws: 連線／發布失敗、必要物件不存在或工作取消。
    private func startPublishing() async throws {
        guard let conn = connection, let stream = output else { throw CancellationError() }
        try Task.checkCancellation()
        publishingStage = "rtmp.connect"
        sendlog(message: "[CaptureEndpoint] session=\(state.id?.uuidString ?? "none") transport=HaishinKit \(CaptureErrorDiagnostics.endpoint(url, key: key))")
        logStage()
        _ = try await conn.connect(url)
        try Task.checkCancellation()
        publishingStage = "rtmp.publish"
        logStage()
        _ = try await stream.publish(key)
        try Task.checkCancellation()
        publishingStage = "published"
        transportWatchdogTask?.cancel()
        transportWatchdogTask = nil
        logStage()
        publishingChanged(true, nil)
    }
    /// 將發布階段映射到上層連線摘要並寫入日誌；已失敗時保留失敗摘要。
    private func logStage() {
        if !telemetry.failed {
            telemetry.stage = publishingStage == "reconnect" ? "reconnect" :
                (publishingStage == "published" ? "published" : (publishingStage == "rtmp.publish" ? "publish" : "tcp"))
            telemetry.stageStartedAt = Date()
            telemetryChanged(telemetry)
        }
        sendlog(message: "[CaptureSource] session=\(state.id?.uuidString ?? "none") mode=\(mode.rawValue) publishPhase=\(publishingStage)")
    }
    /// 遮蔽端點與金鑰後記錄錯誤；RTMP 階段的錯誤另更新推流失敗狀態。
    /// 本函式只回報，不負責停止或釋放資源。
    /// - Parameters:
    ///   - error: 原始錯誤，供診斷展開錯誤型別與原因。
    ///   - stage: 失敗所在階段；以 rtmp. 開頭時標記推流失敗。
    private func logFailure(_ error: Error, stage: String) {
        if stage.hasPrefix("rtmp.") {
            telemetry.failed = true
            telemetryChanged(telemetry)
        }
        let detail = CaptureErrorDiagnostics.describe(error, secrets: [url, key])
        sendlog(message: "[CaptureError] session=\(state.id?.uuidString ?? "none") mode=\(mode.rawValue) stage=\(stage) \(detail)")
    }
    /// 清理失敗的發布工作；有本地錄製時保留錄製，否則結束整次擷取。
    /// 會等待 publishingTask，須由該工作以外的 Task 呼叫，避免等待自己。
    /// - Parameter message: 顯示於上層的錯誤摘要。
    private func publishingFailed(_ message: String) async {
        guard state.id != nil, state.phase != .stopping, !cleaningPublishing else { return }
        telemetry.failed = true
        telemetryChanged(telemetry)
        publishingStage = "failed"
        logStage()
        cleaningPublishing = true
        streamingViable = false
        publishingTask?.cancel()
        await publishingTask?.value; publishingTask = nil
        await stopPublishing()
        if recordingSink == nil { await stopMediaPipeline() }
        cleaningPublishing = false
        guard state.phase != .stopping else { return }
        if hasRecording {
            update(state.phase, message + " 本地錄製繼續。")
        } else { await finish(message: message) }
    }
    /// 停用重連、關閉並卸載 RTMP 輸出；保留 Mixer、診斷探針與本地錄製。
    /// 呼叫端負責先停止發布工作；關閉錯誤不阻斷後續資源清理。
    private func stopPublishing() async {
        if !telemetry.failed, telemetry.stage != "idle" {
            telemetry.stage = "stopped"
            telemetryChanged(telemetry)
        }
        publishingChanged(false, telemetry.failed ? "ScreenCaptureKit 發布失敗" : "ScreenCaptureKit 停止發布")
        if let connection { await connection.setReconnectEnabled(false) }
        if let output {
            logResources(stage: "rtmp.close.begin")
            _ = try? await output.close()
            logResources(stage: "rtmp.close.end")
            await pipeline?.mixer.removeOutput(output)
        }
        logResources(stage: "connection.close.begin")
        _ = try? await connection?.close()
        logResources(stage: "connection.close.end")
        output = nil; connection = nil
    }
    /// 停止音量同步、解除來源回呼並等待取樣工作結束，再卸載探針與收尾錄製。
    /// 釋放 Mixer 管線；SCStream 本身與 RTMP 連線由外層分別停止。
    private func stopMediaPipeline() async {
        if let observer = recordingOrientation {
            sendlog(message: "[RecordingFrame] session=\(state.id?.uuidString ?? "unknown") final \(observer.frameSummary(now: CMClockGetTime(CMClockGetHostTimeClock()).seconds))")
        }
        LiveVolumeModel.shared.endCapture(state.id?.uuidString ?? "none")
        volumeUpdates?.cancel()
        await volumeUpdates?.value; volumeUpdates = nil
        if let pump, let capture {
            try? capture.removeStreamOutput(pump, type: .screen)
            try? capture.removeStreamOutput(pump, type: .audio)
            try? capture.removeStreamOutput(pump, type: .microphone)
        }
        logResources(stage: "pump.finish.begin")
        await pump?.finish()
        if let pump {
            let session = state.id?.uuidString ?? "unknown"
            sendlog(message: "[CaptureVideoProcessing] session=\(session) stage=finished schema=1 \(pump.processing.summary)")
            sendlog(message: "[CaptureCallbacks] session=\(session) stage=finished schema=1 clockComparison=unverified \(pump.callbacks.summary(now: CMClockGetTime(CMClockGetHostTimeClock()).seconds))")
            if let av = pump.avLag.snapshot(
                session: session,
                now: CMClockGetTime(CMClockGetHostTimeClock()).seconds) {
                AVLagModel.shared.record(av)
                sendlog(message: "[AVLag] session=\(session) stage=finished \(av.logLine)")
            }
            let stopTail = CaptureStopTail(
                videoPTS: pump.callbacks.lastPTS(track: .video),
                audioPTS: pump.callbacks.lastPTS(track: .audio),
                micPTS: pump.callbacks.lastPTS(track: .mic))
            sendlog(message: "[CaptureStopTail] session=\(session) \(stopTail.logLine)")
        }
        pump = nil
        logResources(stage: "pump.finish.end")
        if let audioProbe { await pipeline?.mixer.removeOutput(audioProbe) }
        audioProbe = nil
        if let streamDiagnosticsProbe { await pipeline?.mixer.removeOutput(streamDiagnosticsProbe) }
        streamDiagnosticsProbe = nil
        await pipeline?.mixer.stopRunning()
        let recordingGroup = recordingSink?.group
        if let recordingSink {
            await pipeline?.mixer.removeOutput(recordingSink)
            await recordingSink.finish()
            // 收尾完成才標記錄影結束；報告的錄影範圍才會與實際檔案一致。
            AVLagModel.shared.bindRecording(group: recordingSink.group,
                                            startedAt: recordingSink.startedAt)
            AVLagModel.shared.endRecording(group: recordingSink.group)
        }
        recordingSink = nil
        let recordingEnded = recordingGroup.map {
            AVLagModel.shared.recordingGroup == $0.uuidString
        } ?? false
        await AVLagModel.shared.end(completionReason: recordingEnded ? "recordingEnded" : nil)
        mediaPrepared = false
        pipeline = nil
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let identity = ObjectIdentifier(stream)
        let code = (error as NSError).code
        Task { @MainActor [weak self] in
            guard let self, let current = self.capture, ObjectIdentifier(current) == identity,
                  self.state.phase != .stopping else { return }
            self.logFailure(error, stage: "capture.delegateStop")
            await self.finish(message: "系統已停止畫面分享（錯誤碼 \(code)）。", reason: "systemCaptureError")
        }
    }
    /// 不能將仍啟用的共用 session 還原為排他 category，否則會中斷其他 App 播放。
    /// 不停用共用 session：PiP／TTS 可能仍在使用；保持可混音，交回既有擁有者管理。
    private func restoreMixingAudioSession() {
        guard ownsAudioSession else { return }
        defer { ownsAudioSession = false }
        let session = AVAudioSession.sharedInstance()
        guard session.category == .playAndRecord, session.categoryOptions.contains(.mixWithOthers) else {
            logAudioSession("restore.skippedSessionChanged")
            return
        }
        // 實機紀錄顯示：即使兩邊都允許混音，切換 category 仍可能令外部影片暫停。
        // 有其他音訊時不切換、不 deactivate／reactivate；擷取已停止，後續由 PiP/TTS
        // 真正需要音訊時再設定 session。此處也不排程延遲還原，避免稍後再打斷播放。
        if session.isOtherAudioPlaying {
            logAudioSession("restore.deferredOtherAudioPlaying")
            return
        }
        let compatible = priorCategory == .playback || priorCategory == .playAndRecord || priorCategory == .multiRoute
        let category: AVAudioSession.Category = compatible ? (priorCategory ?? .playback) : .playback
        let mode: AVAudioSession.Mode = compatible ? (priorMode ?? .default) : .default
        var options: AVAudioSession.CategoryOptions = compatible ? priorOptions : []
        options.remove(.duckOthers)
        options.remove(.interruptSpokenAudioAndMixWithOthers)
        options.insert(.mixWithOthers)
        do {
            logAudioSession("restore.begin")
            if session.category != category || session.mode != mode || session.categoryOptions != options {
                try session.setCategory(category, mode: mode, options: options)
            }
            logAudioSession("restore.mixingComplete")
        } catch {
            // 失敗時維持現有混音設定，不再嘗試排他還原或重新啟用。
            logFailure(error, stage: "audioSession.restoreMixing")
        }
    }
    /// 記錄主 App 音訊 session 的類別、混音選項及路由，供追查外部播放中斷。
    /// - Parameter event: 呼叫端提供的生命週期事件名稱。
    private func logAudioSession(_ event: String) {
        let audio = AVAudioSession.sharedInstance()
        let outputs = audio.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        sendlog(message: "[CaptureAudio] session=\(state.id?.uuidString ?? "none") event=\(event) category=\(audio.category.rawValue) mode=\(audio.mode.rawValue) options=\(audio.categoryOptions.rawValue) otherAudio=\(audio.isOtherAudioPlaying) outputs=\(outputs)")
    }
    /// 訂閱音訊中斷與路由變更，僅記錄事件，不自行重啟擷取或修改音訊設定。
    /// 觀察者由 finish(message:) 統一移除；每次啟動只呼叫一次。
    /// - Parameter token: 寫入事件日誌的本次擷取識別碼。
    private func observeAudioSession(token: UUID) {
        let center = NotificationCenter.default
        let interruption = center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue
            sendlog(message: "[CaptureAudio] session=\(token) event=interruption type=\(type.map(String.init) ?? "unknown") options=\(options.map(String.init) ?? "unknown")")
        }
        let route = center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            sendlog(message: "[CaptureAudio] session=\(token) event=routeChange reason=\(reason.map(String.init) ?? "unknown")")
        }
        audioObservers = [interruption, route]
    }
    /// 每三十秒及收尾 await 邊界記錄本程序用量；不代表廣播擴展用量。
    private func logResources(stage: String) {
        let memory = DeviceInfo.memoryBreakdown
        let values = String(format: "footprintMB=%.1f compressedMB=%.1f residentMB=%.1f availableMB=%.1f",
                            memory.footprintMB, memory.compressedMB, memory.residentMB, memory.availableMB)
        sendlog(message: "[CaptureResources] session=\(state.id?.uuidString ?? "none") stage=\(stage) \(values)")
    }
    /// 擷取期間避免前景自動鎖定；只保存並還原呼叫前的狀態，不假設原本一定是 false。
    private func beginIdleTimerAssertion() {
        guard previousIdleTimerDisabled == nil else { return }
        previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        sendlog(message: "[CaptureScreen] idleTimerDisabled=true previous=\(previousIdleTimerDisabled ?? false)")
    }

    private func endIdleTimerAssertion() {
        guard let previous = previousIdleTimerDisabled else { return }
        previousIdleTimerDisabled = nil
        UIApplication.shared.isIdleTimerDisabled = previous
        sendlog(message: "[CaptureScreen] idleTimerDisabled=\(previous)")
    }

    func stop() async { await finish(message: nil, reason: "driverStopRequested") }
    /// 結束整次擷取：取消並等待背景工作，收尾錄製、RTMP、Mixer 與系統觀察者。
    /// 收尾期間重複呼叫直接返回；完成後釋放音訊所有權並通知上層回到 idle。
    /// 不可由 operation／diagnostics／publishingTask 本身直接等待此函式，以免自我等待。
    /// - Parameter message: 收尾完成後顯示的訊息；正常停止可傳 nil。
    private func finish(message: String?, reason: String = "internalFinish") async {
        guard let token = state.id, state.phase != .stopping else { return }
        let started = CACurrentMediaTime()
        func mark(_ stage: String) {
            sendlog(message: "[CaptureSource] session=\(token) finish stage=\(stage) elapsedMs=\(Int((CACurrentMediaTime() - started) * 1000))")
        }
        sendlog(message: "[CaptureStop] session=\(token) reason=\(reason) phase=\(state.phase.rawValue) publishPhase=\(publishingStage) hasErrorMessage=\(message != nil)")
        mark("begin")
        sendlog(message: "[CaptureSource] session=\(token) stopping publishPhase=\(publishingStage)")
        state.stopping(); update(.stopping, nil)
        serverStatusTask?.cancel(); serverStatusTask = nil
        transportWatchdogTask?.cancel(); transportWatchdogTask = nil
        operation?.cancel(); diagnostics?.cancel()
        mark("diagnostics.wait")
        await awaitAtMost(2, task: diagnostics); diagnostics = nil
        mark("operation.wait")
        await awaitAtMost(3, task: operation); operation = nil
        publishingTask?.cancel()
        mark("publishing.wait")
        await awaitAtMost(3, task: publishingTask); publishingTask = nil
        let cleaningDeadline = CACurrentMediaTime() + 3
        while cleaningPublishing && CACurrentMediaTime() < cleaningDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        mark("cleaningPublishing.end")
        if let capture {
            recording?.detach(from: capture)
            logAudioSession("capture.stopBegin")
            let stopper = Task { try? await capture.stopCapture() }
            await awaitAtMost(5, task: stopper)
            logAudioSession("capture.stopEnd")
        }
        if let recordingOrientation, let capture {
            try? capture.removeStreamOutput(recordingOrientation, type: .screen)
        }
        if let recording {
            let waiter = Task { await recording.awaitCompletion() }
            await awaitAtMost(20, task: waiter)
        }
        recording = nil; recordingOrientation = nil
        mark("stopPublishing")
        let publishStop = Task { await self.stopPublishing() }
        await awaitAtMost(5, task: publishStop)
        mark("stopMediaPipeline")
        let mediaStop = Task { await self.stopMediaPipeline() }
        await awaitAtMost(5, task: mediaStop)
        capture = nil
        let picker = SCContentSharingPicker.shared
        picker.remove(self); picker.isActive = false
        restoreMixingAudioSession()
        logAudioSession("capture.cleanupComplete")
        for observer in audioObservers { NotificationCenter.default.removeObserver(observer) }
        audioObservers.removeAll()
        CaptureAudioOwnership.shared.end()
        endIdleTimerAssertion()
        MemoryRelief.releaseNonCritical(reason: "capture.finished")
        mark("complete")
        let wasCurrent = state.id == token
        state.finish(token)
        if wasCurrent { update(.idle, message) }
    }

    /// 等待背景工作最多 N 秒；逾時仍繼續收尾，避免 UI 永久停在 stopping。
    private func awaitAtMost<T>(_ seconds: Double, task: Task<T, Never>?) async {
        guard let task else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = FinishResumeOnce(continuation)
            Task { _ = await task.value; once.resume() }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                once.resume()
            }
        }
    }
}
#endif

