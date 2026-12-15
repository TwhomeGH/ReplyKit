import Foundation
import os




// 全局共用時間 liveApp格式器
struct StaticFormatter {
    static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_TW")
        f.dateFormat = "yyyy/MM/dd aHH:mm:ss.SSS"
        return f
    }()
}

// MARK: TimeFormat
func formattedTime() -> String {
    let formatter = StaticFormatter.formatter
    return formatter.string(from: Date())
}

// MARK: - Remote Logging
//func sendRemoteLog(title: String = "ReplyKit", message: String) {
//    guard let urlString = userDefaults?.string(forKey: "logURL"),
//          let url = URL(string: urlString) else {
//        print("❌ URL 無效")
//        return
//    }
//
//    let timeString = formattedTime()
//    let json: [String: Any] = [
//        "title": title,
//        "body": message,
//        "time": timeString
//    ]
//
//    guard let httpBody = try? JSONSerialization.data(withJSONObject: json) else {
//        print("❌ JSON 轉換失敗")
//        return
//    }
//
//    var request = URLRequest(url: url)
//    request.httpMethod = "POST"
//    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
//    request.httpBody = httpBody
//
//    URLSession.shared.dataTask(with: request) { data, response, error in
//        if let error = error {
//            print("❌ 發送失敗:", error)
//            return
//        }
//
//        if let data = data,
//           let responseString = String(data: data, encoding: .utf8) {
//            print("✅ 收到回應:", responseString)
//        }
//    }.resume()
//}

// MARK: RemoteLogger
final class RemoteLogger {
    private var buffer: [[String: Any]] = []
    private var isFlushing = false


    private let queue = DispatchQueue(label: "com.liveapp.remoteLogger", qos: .utility)

    // MARK: flushTime
    private let flushInterval: TimeInterval = 1.0
    private var flushTimer: DispatchSourceTimer?

    private let maxLogCount = 500  // 500 條 上限，可自行調整


    private var logURL: URL? = URL(string:RPConfig.shared.logURL)



    init() {

        
        logger.debug("RPlogURL: \(self.logURL?.absoluteString ?? "nil")")


        setupFlushTimer()

    }

    deinit {
        flushTimer?.setEventHandler {}  // 清空 closure
        flushTimer?.cancel()
        flushTimer = nil

        // 直接清理 buffer，不用呼叫 flush() 觸發 URLSession
        buffer.removeAll()

    }

    func addDebugLog(title:String = "ReplyKit[Remote]", _ msg:String = ""){

        let time = Date()
        let entry: [String: Any] = ["title": title, "body": msg, "time": time.description]


        self.buffer.append(entry)
        logger.debug("RemoteLogBuffer:\(msg)")
    }

    func log(title: String, message: String) {
        let time = Date()
        let entry: [String: Any] = ["title": title, "body": message, "time": time.description]

        queue.async { [self] in
            self.buffer.append(entry)

            // ✅ 不再每條 log 立即計算 JSON 大小
            // 只在 flush 時才計算整個 buffer 的大小
            if self.buffer.count >=  maxLogCount { // 可設定條數閾值，也可保持 flushInterval 控制
                self.flush()
            }
        }
    }

    func flush() {
        queue.async { [weak self] in
            guard let self = self, !self.buffer.isEmpty, let url = self.logURL, !self.isFlushing else { return }


            defer {
                self.buffer.removeAll()
            }
            
            let logsToSend = self.buffer
            
            self.isFlushing = true

            let payload: [String: Any] = [
                "logs": logsToSend
            ]

            // ✅ 只在 flush 時一次性序列化整個 buffer
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
                return
            }

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            
            request.httpBody = body

            URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
                guard let self = self else { return }
                defer { self.isFlushing = false }

                if error != nil {
                    self.queue.sync {
                        self.isFlushing = false
                        self.buffer.insert(contentsOf: logsToSend, at: 0)
                    }
                } else {
                    self.queue.sync {
                        self.isFlushing = false
                    }
                }

            }.resume()
        }
    }


    private func setupFlushTimer() {

        // 先取消舊的 timer
        flushTimer?.cancel()
        flushTimer = nil

        flushTimer = DispatchSource.makeTimerSource(queue: queue)
        flushTimer?.schedule(deadline: .now() + flushInterval, repeating: flushInterval)
        flushTimer?.setEventHandler { [weak self] in
            self?.flush()
        }
        flushTimer?.resume()

        
    }


}



// MARK: New LogManager
final class LogManager {
    static let shared = LogManager()

    enum Mode { case local, remote, both }

    // 高頻 frame log 累計器：合併多筆 dispatch 為一筆 summary
    final class LogBatcher {
        private let queue = DispatchQueue(label: "com.liveapp.logBatcher")
        private var counters: [String: Int] = [:]
        private var lastMessages: [String: String] = [:]

        func add(title: String, message: String) {
            queue.async { [weak self] in
                guard let self = self else { return }
                self.counters[title, default: 0] += 1
                self.lastMessages[title] = message
            }
        }

        // ⚠️ 注意：sync 會阻塞呼叫者直到 pending add 全部處理完。
        // 只能從背景線程（flush timer / termination）呼叫，切勿在媒體處理線程直接呼叫。
        func flush() -> [String] {
            queue.sync { [weak self] in
                guard let self = self else { return [] }
                let result = self.counters.map { title, count in
                    let last = self.lastMessages[title] ?? ""
                    return "\(title) \(count) frames [\(last)]"
                }
                self.counters.removeAll()
                self.lastMessages.removeAll()
                return result
            }
        }
    }

    let batcher = LogBatcher()
    // 合計為 summary 的 title 前綴
    static let batchedTitles: Set<String> = ["[VFrame]", "[AudioFRAME]", "[VProc]", "[VHealth]", "[AHealth]"]

    private let logQueue = DispatchQueue(
        label: "com.liveapp.logQueue",
        qos: .background
    )

    private var localLogBuffer: [String] = []
    private let maxRingBufferEntries = 1000

    private let groupID = "group.nuclear.liveAPP"
    private let maxForceFlushLines = 200

    // MARK: flush寫入間隔
    var flushInterval: TimeInterval = 1.0
    private var flushTimer: DispatchSourceTimer?

    var isActive = true

    private var lastNotifyTime: Date = .distantPast
    var notifyThrottle: TimeInterval = 2.0

    private var remoteLogger: RemoteLogger?

    var mode: Mode = .local {
        didSet {
            switch mode {
            case .remote:
                if remoteLogger == nil {
                    remoteLogger = RemoteLogger()
                }
            case .local:
                remoteLogger?.flush()
                remoteLogger = nil
            case .both:
                if remoteLogger == nil {
                    remoteLogger = RemoteLogger()
                }
            }
        }
    }

    func setMode(_ Num:Int = 1){


        switch Num {
        case 0:
            self.mode = .remote
            
            remoteLogger?.addDebugLog("logMode : 只在外部")

        case 1:
            self.mode = .local
            addDebugLog("logMode : 只在App")
        case 2:
            self.mode = .both
            addDebugLog("logMode : 同時App + 外部")

            remoteLogger?.addDebugLog("logMode : 同時App + 外部")


        default:
            self.mode = .local
            addDebugLog("logMode : 只在App")

        }

    }



    func addDebugLog(title:String = "ReplyKit[Local]", _ msg:String = ""){

        let logMessage = "\(formattedTime()): \(title) : \(msg) \n"

        logQueue.async(flags: .barrier) { [weak self] in
            guard let self = self else { return }

            self.localLogBuffer.append(logMessage)
            if self.localLogBuffer.count > self.maxRingBufferEntries {
                self.localLogBuffer.removeFirst(self.localLogBuffer.count - self.maxRingBufferEntries)
            }

            guard !RPConfig.isSideload else { return }
            self.enqueueEarlyLog(logMessage)
            logger.debug("LogBuffer:\(msg)")
        }

    }

    private init() {
        setupFlushTimerLocked()
    }

    // MARK: 提前結束
    func forceFlush() {
        logQueue.sync { self.forceFlushLocked() }
    }

    private func forceFlushLocked() {
        guard !localLogBuffer.isEmpty else { return }
        let bufferCopy = localLogBuffer
        localLogBuffer = []

        // 合計 batcher 高頻 log
        let batched = batcher.flush()
        let entries: [String]
        if batched.isEmpty {
            entries = bufferCopy
        } else {
            var combined = batched
            combined.append(contentsOf: bufferCopy)
            entries = combined
        }

        notifyMainAppIfNeeded(forceNotify: true)

        if RPConfig.shared.enableSocketLog {
            let limited = Array(entries.suffix(maxForceFlushLines))
            SocketClient.shared.sendLogBatch(entries: limited, force: true)
        } else {
            let text = entries.joined()
            writeLogToFile(text)
        }

        flushTimer?.cancel()
        flushTimer = nil
        remoteLogger?.flush()
        remoteLogger = nil
        isActive = false

        // 結束前把尚未寫入的 early-log 一併落盤，並送出最後的 IO 失敗摘要
        logQueue.async { [weak self] in self?.flushEarlyLog() }
        flushIOFailures()
        
    }

    func log(title: String = "ReplyKit", message: String, flushImmediately: Bool = false) {
        guard isActive else { return }

        let logMessage = "\(formattedTime()): \(title): \(message)\n"

        logQueue.async(flags: .barrier)  { [weak self] in
            guard let self = self else { return }


            switch self.mode {
            case .local:
                self.localLogBuffer.append(logMessage)
                if self.localLogBuffer.count > self.maxRingBufferEntries {
                    self.localLogBuffer.removeFirst(self.localLogBuffer.count - self.maxRingBufferEntries)
                }
                if flushImmediately {
                    self.flushLocalLogs()
                }

            case .remote:
                self.remoteLogger?.log(title: title, message: message)

            case .both:
                self.localLogBuffer.append(logMessage)
                if self.localLogBuffer.count > self.maxRingBufferEntries {
                    self.localLogBuffer.removeFirst(self.localLogBuffer.count - self.maxRingBufferEntries)
                }
                if flushImmediately {
                    self.flushLocalLogs()
                }
                self.remoteLogger?.log(title: title, message: message)
            }
        }

        logQueue.async { [weak self] in
            guard let self = self, !RPConfig.isSideload else { return }
            self.enqueueEarlyLog(logMessage)
        }
    }

    func discardBuffer() {
        logQueue.async(flags: .barrier) { [weak self] in
            self?.localLogBuffer.removeAll()
        }
    }

    func setupFlushTimer() {
        logQueue.sync { self.setupFlushTimerLocked() }
    }

    private func setupFlushTimerLocked() {
        flushTimer?.cancel()
        flushTimer = nil

        isActive = true
        lastNotifyTime = Date()

        flushTimer = DispatchSource.makeTimerSource(queue: logQueue)
        flushTimer?.schedule(deadline: .now() + flushInterval, repeating: flushInterval)
        flushTimer?.setEventHandler { [weak self] in
            guard let self = self else { return }
            if self.mode == .local || self.mode == .both {
                // onLogPage 為 false 時只清空 buffer，不寫入檔案或 socket
                // 側載模式無 App Group，必須強制走 socket，不受 onLogPage 限制
                // ring buffer 自動 drop 最舊的，overflow 不累積
                if RPConfig.isSideload || RPConfig.shared.onLogPage {
                    self.flushLocalLogs()
                } else {
                    self.localLogBuffer.removeAll()
                }
            }
        }
        flushTimer?.resume()
    }

    private func flushLocalLogs(forceNotify: Bool = false) {
        guard !localLogBuffer.isEmpty else { return }

        let bufferCopy = localLogBuffer
        localLogBuffer = []

        // 合計 batcher 中的高頻 frame log（[VFrame] × N, [AudioFRAME] × N, ...）
        let batched = batcher.flush()
        let entries: [String]
        if batched.isEmpty {
            entries = bufferCopy
        } else {
            var combined = batched
            combined.append(contentsOf: bufferCopy)
            entries = combined
        }

        notifyMainAppIfNeeded(forceNotify: forceNotify)

        if RPConfig.shared.enableSocketLog {
            DispatchQueue.global(qos: .utility).async {
                SocketClient.shared.sendLogBatch(entries: entries, force: true)
            }
        } else {
            let text = entries.joined()
            writeLogToFile(text)
        }
    }

    // MARK: log 寫入失敗的帶外診斷（有界摘要：每 ioFailureFlushDelay 秒最多一則）
    // logQueue 為 concurrent，故以 ioFailureLock 保護計數與排程。
    private let ioFailureLock = NSLock()
    private var ioFailureCount = 0
    private var ioLastError: String?
    private var ioFailureFlushItem: DispatchWorkItem?
    private let ioFailureFlushDelay: TimeInterval = 60

    /// 檔案寫入失敗累積成有界摘要（OSLog + socket 診斷），
    /// 不回流 log 管線（sendlog/early-log），避免寫入失敗→再寫 log→再失敗的回饋迴圈。
    private func recordIOFailure(_ context: String, _ error: Error) {
        ioFailureLock.lock()
        ioFailureCount += 1
        ioLastError = "\(context): \(error)"
        if ioFailureFlushItem == nil {
            let item = DispatchWorkItem { [weak self] in self?.flushIOFailures() }
            ioFailureFlushItem = item
            logQueue.asyncAfter(deadline: .now() + ioFailureFlushDelay, execute: item)
        }
        ioFailureLock.unlock()
    }

    private func flushIOFailures() {
        ioFailureLock.lock()
        ioFailureFlushItem = nil
        let count = ioFailureCount
        let last = ioLastError ?? ""
        ioFailureCount = 0
        ioLastError = nil
        ioFailureLock.unlock()
        guard count > 0 else { return }
        let windowSec = Int(ioFailureFlushDelay)
        logger.debug("[LogIO] 近 \(windowSec) 秒 \(count) 次寫入失敗；最後: \(last)")
        SocketClient.shared.sendPayload([
            "type": "diagnostic",
            "subsystem": "logio",
            "source": "extension",
            "count": count,
            "lastError": last
        ])
    }

    /// 每批以 UUID 檔案原子發布；主 App 只讀完成的 .log，不與活動寫入競爭。
    private var lastSealedPrune = Date.distantPast

    private func sealLogBatch(_ text: String, channel: String) {
        guard !RPConfig.isSideload else { return }
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let root = base.appendingPathComponent("SealedExtensionLogs", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let name = String(format: "%020.0f", Date().timeIntervalSince1970 * 1000)
                + "-extension-" + channel + "-" + UUID().uuidString + ".log"
            try SealedLogAccess.withLock(directory: root) {
                try Data(text.utf8).write(to: root.appendingPathComponent(name), options: .atomic)
                if Date().timeIntervalSince(lastSealedPrune) >= 60 {
                    lastSealedPrune = Date()
                    let files = try FileManager.default.contentsOfDirectory(at: root,
                        includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
                        .filter { url in
                            let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                            return url.pathExtension == "log" && info.isRegularFile == true && info.isSymbolicLink != true
                        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
                    var bytes = try files.reduce(Int64(0)) { $0 + Int64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
                    var count = files.count
                    for file in files where bytes > 256 * 1024 * 1024 || count > 10000 {
                        let size = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                        let notice = "擴展交接容量／檔案數超限，最近清理或準備清理：\(file.lastPathComponent)。歷史可能不完整。"
                        try Data(notice.utf8).write(to: root.appendingPathComponent("retention-notice.txt"), options: .atomic)
                        try FileManager.default.removeItem(at: file)
                        bytes -= size; count -= 1
                    }
                }
            }
        } catch { recordIOFailure("seal extension log", error) }
    }

    private func writeLogToFile(_ text: String) {
        sealLogBatch(text, channel: "normal")
    }

    // MARK: early 通道批次封存（不可變檔案交接）
    // 逐筆 write 會產生大量小 syscall（高頻 [VFrame]/[AudioFRAME]），故改為
    // 累積成緩衝，滿 earlyLogFlushThreshold 筆或每 earlyLogFlushDelay 秒寫一次。
    // early-log 為 force-quit 兜底，最壞情況遺失約一個 flush 週期（與 log.txt 批次一致）。
    private let earlyLogLock = NSLock()
    private var earlyLogPending: [String] = []
    private var earlyLogFlushItem: DispatchWorkItem?
    private let earlyLogFlushDelay: TimeInterval = 1.0
    private let earlyLogFlushThreshold = 50

    /// 累積一筆 early-log；滿門檻立即寫入，否則排程延遲寫入。
    /// 只在 logQueue 上呼叫（enqueue 與 flush 同一條佇列）。
    private func enqueueEarlyLog(_ text: String) {
        guard !RPConfig.isSideload else { return }
        earlyLogLock.lock()
        earlyLogPending.append(text)
        let reachedThreshold = earlyLogPending.count >= earlyLogFlushThreshold
        earlyLogLock.unlock()

        if reachedThreshold {
            flushEarlyLog()
        } else {
            scheduleEarlyLogFlush()
        }
    }

    private func scheduleEarlyLogFlush() {
        earlyLogLock.lock()
        guard earlyLogFlushItem == nil else {
            earlyLogLock.unlock()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            self?.flushEarlyLog()
        }
        earlyLogFlushItem = item
        earlyLogLock.unlock()
        logQueue.asyncAfter(deadline: .now() + earlyLogFlushDelay, execute: item)
    }

    /// 把累積的 early-log 一次寫入。logQueue 是 concurrent，故以 earlyLogLock
    /// 保護 pending 與 flush item。
    private func flushEarlyLog() {
        earlyLogLock.lock()
        earlyLogFlushItem?.cancel()
        earlyLogFlushItem = nil
        let lines = earlyLogPending
        earlyLogPending.removeAll()
        earlyLogLock.unlock()
        guard !lines.isEmpty else { return }
        writeEarlyLogToFile(lines.joined())
    }

    private func writeEarlyLogToFile(_ text: String) {
        sealLogBatch(text, channel: "early")
    }

    // MARK: - 通知主 App（優化版）
    private func notifyMainAppIfNeeded(forceNotify: Bool = false) {

        let now = Date()

//        logger
//            .debug(
//                "last?:\(self.lastNotifyTime.timeIntervalSinceNow) 通知->\(self.notifyThrottle)"
//            )
        // 設定浮動範圍 1~3 秒
        let throttleWithJitter = Double.random(in: 1...notifyThrottle)


        if !forceNotify && lastNotifyTime
            .timeIntervalSinceNow > -throttleWithJitter {
            logger
                .debug(
                    "last:\(self.lastNotifyTime.timeIntervalSinceNow) 跳過通知->\(throttleWithJitter)"
                )
            return
        }


        lastNotifyTime = now

        // 直接在 logQueue 執行，避免不必要的 context switch
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName("liveAPP.log" as CFString),
            nil,
            nil,
            true
        )
    }

    // MARK: - 時間格式化
    private func formattedTime() -> String {
        let formatter = StaticFormatter.formatter
        return formatter.string(from: Date())
    }
}






// MARK: RPConfig - 全局配置管理

final class RPConfig {
    static let shared = RPConfig()

    private let stateLock = NSLock()

    func withState<T>(_ block: (inout State) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return block(&state)
    }

    func readState<T>(_ block: (State) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return block(state)
    }


    struct State {
        // RTMP 配置
        var RTMPURL : String?
        var RTMPKey : String?

        var h264level : String = "AutoMain"
        var videoCodec : String = "H264"
        var hevcLevel : String = "Main"
        var BitRateMode: Int = 0
        var BufferCount : Int = -1
        var BitRate : Int = 5_000_000
        var ChangeBit : Bool = false

        var isLowLatencyRateControlEnabled : Bool = false
        var allowFrameReordering : Bool = false
        var h264useCAVLC:Bool = false
        var vtSpeedPriority: Bool = false
        var useEnhancedRTMP : Bool = true
        var isOringinAudio : Bool = true

        var useBic : Bool = false

        var Rotate : Int = 90
        var RotateOriginal : Bool = false

        // 輸出寬高
        var ADWidth : Int = 0
        var ADHeight : Int = 0

        var ODWidth : Int = 0
        var ODHeight : Int = 0

        /// ReplayKit 與 ScreenCaptureKit 共用的輸出畫布政策。
        var streamFramePolicy: String = StreamFramePolicy.standard.rawValue

        // 音訊處理
        /// Mixer 輸出取樣率；由 HaishinKit 重取樣，預設 48 kHz。
        var audioSampleRate: Float64 = StreamAudioSampleRate.defaultRate
        /// Mixer 輸出聲道數；由主 App 設定或 Socket 傳入，預設 stereo。
        var audioChannels: UInt32 = StreamAudioChannels.defaultChannels
        /// ReplayKit 擴展的編碼前原始影格 byte budget；由 Socket 覆寫側載設定。
        var replayKitVideoBufferMB: Int = VideoInputBufferSettings.replayKitDefaultMB
        var replayKitVideoBufferDurationMS: Int = VideoInputBufferSettings.replayKitDefaultDurationMS
        var AppVolume : Double = 1.0
        var MicVolume : Double = 1.0

        var AppVolumeAdd : Double = 1.0
        var MicVolumeAdd : Double = 1.0

        // 降噪處理
        var enableNoiseFix : Bool = false
        
        // 回音處理
        var enableEchoFix : Bool = false 
        // 自動增益
        var enableAGCFix : Bool = false
        // Metal 加速降噪
        var enableMetalAudio : Bool = false

        // 關鍵幀間隔（秒），0=編碼器自動，>0=固定
        var KeyFrameInterval : Int = 2

        // RTMP 內部日誌
        var enableRTMPLog : Bool = true

    }

    var state: State


    // MARK: - Public control API
    // ======================================================
    // 🎛 unified Audio state update
    // ======================================================
    func updateAudio(
                    isOringinAudio:Bool? = nil,
                    AppVolume:Double? = nil,
                    MicVolume:Double? = nil,
                    AppVolumeAdd:Double? = nil,
                    MicVolumeAdd:Double? = nil,
                    enableNoiseFix:Bool? = nil,
                    enableEchoFix:Bool? = nil,
                    enableAGCFix:Bool? = nil,
                    enableMetalAudio:Bool? = nil 
                    ) {

            if let isOringinAudio = isOringinAudio {
                self.state.isOringinAudio = isOringinAudio
            }

            if let AppVolume = AppVolume {
                self.state.AppVolume = AppVolume
            }
            if let MicVolume = MicVolume {
                self.state.MicVolume = MicVolume
            }
            
            if let AppVolumeAdd = AppVolumeAdd {
                self.state.AppVolumeAdd = AppVolumeAdd
            }
            if let MicVolumeAdd = MicVolumeAdd {
                self.state.MicVolumeAdd = MicVolumeAdd
            }


            if let enableNoiseFix = enableNoiseFix {
                self.state.enableNoiseFix = enableNoiseFix 
            }

            if let enableEchoFix = enableEchoFix {
                self.state.enableEchoFix = enableEchoFix 
            }
            
            if let enableAGCFix = enableAGCFix {
                self.state.enableAGCFix = enableAGCFix 
            }

            if let enableMetalAudio = enableMetalAudio {
                self.state.enableMetalAudio = enableMetalAudio
            }

    }

    // MARK: - Public control API
    // ======================================================
    // 🎛 unified state update
    // ======================================================
    func updateState(RTMPURL:String? = nil,
                     RTMPKey:String? = nil,
                     h264level:String? = nil,
                     videoCodec:String? = nil,
                     hevcLevel:String? = nil,
                     BitRateMode:Int? = nil,
                     BufferCount:Int? = nil,
                     BitRate:Int? = nil,
                     ChangeBit:Bool? = nil,
                      isLowLatencyRateControlEnabled:Bool? = nil,
                      allowFrameReordering:Bool? = nil, 
                      h264useCAVLC:Bool? = nil,
                      vtSpeedPriority:Bool? = nil,
                      useEnhancedRTMP:Bool? = nil,
                      useBic:Bool? = nil,
                     Rotate:Int? = nil,
                     RotateOriginal:Bool? = nil,
                     ADWidth:Int? = nil,
                     ADHeight:Int? = nil,
                     ODWidth:Int? = nil,
                     ODHeight:Int? = nil,
                     streamFramePolicy:String? = nil,
                     audioSampleRate:Float64? = nil,
                     audioChannels:UInt32? = nil,
                     replayKitVideoBufferMB:Int? = nil,
                     replayKitVideoBufferDurationMS:Int? = nil,
                      KeyFrameInterval:Int? = nil,
                      enableRTMPLog:Bool? = nil,
                      ) {

            if let RTMPURL = RTMPURL {
                self.state.RTMPURL = RTMPURL
            }

            if let RTMPKey = RTMPKey {
                self.state.RTMPKey = RTMPKey
            }


            if let h264level = h264level {
                self.state.h264level = h264level
            }

            if let videoCodec = videoCodec {
                self.state.videoCodec = videoCodec
            }

            if let hevcLevel = hevcLevel {
                self.state.hevcLevel = hevcLevel
            }

            if let BitRateMode = BitRateMode {
                self.state.BitRateMode = min(BitRateMode, 2)
            }

            if let BufferCount = BufferCount {
                self.state.BufferCount = BufferCount
            }

            if let BitRate = BitRate {
                self.state.BitRate = BitRate
            }
            

            if let ChangeBit = ChangeBit {
                self.state.ChangeBit = ChangeBit
            }


            if let isLowLatencyRateControlEnabled = isLowLatencyRateControlEnabled {
                self.state.isLowLatencyRateControlEnabled = isLowLatencyRateControlEnabled
            }

            if let allowFrameReordering = allowFrameReordering {
                self.state.allowFrameReordering = allowFrameReordering
            }

            if let h264useCAVLC = h264useCAVLC {
                self.state.h264useCAVLC = h264useCAVLC
            }

            if let vtSpeedPriority = vtSpeedPriority {
                self.state.vtSpeedPriority = vtSpeedPriority
            }

            if let useEnhancedRTMP = useEnhancedRTMP {
                self.state.useEnhancedRTMP = useEnhancedRTMP
            }

            if let useBic = useBic {
                self.state.useBic = useBic
            }

            if let Rotate = Rotate {
                self.state.Rotate = Rotate
            }

            if let RotateOriginal = RotateOriginal {
                self.state.RotateOriginal = RotateOriginal
            }

            if let ADWidth = ADWidth {
                self.state.ADWidth = ADWidth
                sendlog(message:"原始寬度:\(String(describing: ADWidth))")
                
            }
            if let ADHeight = ADHeight {
                self.state.ADHeight = ADHeight
                sendlog(message:"原始高度:\(String(describing: ADHeight))")
            }
            if let ODWidth = ODWidth {
                self.state.ODWidth = ODWidth
                sendlog(message:"輸出寬度:\(String(describing: ODWidth))")
            }
            if let ODHeight = ODHeight {
                self.state.ODHeight = ODHeight

                sendlog(message:"輸出高度:\(String(describing: ODHeight))")
            }

            if let streamFramePolicy = streamFramePolicy {
                self.state.streamFramePolicy = StreamFramePolicy(rawValue: streamFramePolicy)?.rawValue
                    ?? StreamFramePolicy.standard.rawValue
            }

            if let audioSampleRate = audioSampleRate {
                self.state.audioSampleRate = audioSampleRate > 0
                    ? audioSampleRate
                    : StreamAudioSampleRate.defaultRate
            }

            if let audioChannels = audioChannels {
                self.state.audioChannels = audioChannels == 1 ? 1 : StreamAudioChannels.defaultChannels
            }

            if let replayKitVideoBufferMB = replayKitVideoBufferMB {
                self.state.replayKitVideoBufferMB = replayKitVideoBufferMB
            }
            if let replayKitVideoBufferDurationMS = replayKitVideoBufferDurationMS {
                self.state.replayKitVideoBufferDurationMS = replayKitVideoBufferDurationMS
            }

            if let KeyFrameInterval = KeyFrameInterval {
                self.state.KeyFrameInterval = KeyFrameInterval
            }

            if let enableRTMPLog = enableRTMPLog {
                self.state.enableRTMPLog = enableRTMPLog
            }

    }


    // 日誌相關
    var enableTimeDebug:Bool
    var enablePipelineLog:Bool = false
    var enableSocketLog: Bool = false
    var enableRotateLog: Bool = false

    static var isSideload: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.nuclear.liveAPP") == nil
    }

    var enableLog: Bool = true
    var logMode: Int = 1
    var onLogPage: Bool = false

    var onAudioPage : Bool = false

    var logURL:String = "http://192.168.0.242:3000/post"

    // 其他配置
    var maxInflightFrames: Int = 4

    private init() {

        logMode=SharedDefaults.group?.integer(forKey: "logMode")
        ?? 1

        logURL = SharedDefaults.group?.string(forKey: "logURL") ?? "http://192.168.0.242:3000/post"


        enableTimeDebug = SharedDefaults.group?
            .bool(forKey: "EnableTimeDebug") ?? false

        enablePipelineLog = SharedDefaults.group?
            .bool(forKey: "EnablePipelineLog") ?? false

        enableRotateLog = SharedDefaults.group?.bool(forKey: "EnableRotatelog") ?? false

        enableSocketLog = SharedDefaults.group?.bool(forKey: "EnableSocketlog") ?? false
        if Self.isSideload {
            enableSocketLog = true
        }

        enableLog=SharedDefaults.group?.bool(forKey: "Enablelog")
        ?? true

        onLogPage=SharedDefaults.group?.bool(forKey: "onlogPage")
        ?? true

        onAudioPage=SharedDefaults.group?.bool(forKey: "onAudioPage") ?? false

        

        self.state = State(
            RTMPURL: nil,
            RTMPKey: nil,
            h264level:SharedDefaults.group?.string(forKey: "h264level") ?? "AutoMain",
            videoCodec: SharedDefaults.group?.string(forKey: "videoCodec") ?? "H264",
            hevcLevel: SharedDefaults.group?.string(forKey: "hevcLevel") ?? "Main",
            BufferCount:SharedDefaults.group?.integer(forKey: "BufferCount") ?? -1,
            BitRate:SharedDefaults.group?.integer(forKey: "bitRate") ?? StreamBitrateDefaults.defaultVideoBitrate,
            
            ChangeBit:SharedDefaults.group?.bool(forKey: "ChangeBit") ?? false,
            isLowLatencyRateControlEnabled:SharedDefaults.group?.bool(forKey: "isLowLatencyRateControlEnabled") ?? false,
            allowFrameReordering:SharedDefaults.group?.bool(forKey: "allowFrameReordering") ?? false,
            h264useCAVLC:SharedDefaults.group?.bool(forKey: "h264useCAVLC") ?? false,
            vtSpeedPriority: SharedDefaults.group?.object(forKey: "vtSpeedPriority") as? Bool
                ?? (SharedDefaults.group?.bool(forKey: "h264useCAVLC") ?? false),
            useEnhancedRTMP:SharedDefaults.group?.object(forKey: "useEnhancedRTMP") as? Bool ?? true,
            isOringinAudio: (SharedDefaults.group?.object(forKey: "isOringinAudio") as? Bool) ?? true,
            useBic:SharedDefaults.group?.bool(forKey: "useBic") ?? false,
            
            // 方向處理
            Rotate: (SharedDefaults.group?.object(forKey: "Rotate") as? Int) ?? 90,

            RotateOriginal:SharedDefaults.group?.object(forKey: "RotateOriginal") as? Bool ?? false,

             // Width 給GPU處理用的寬高
            ADWidth:SharedDefaults.group?.integer(forKey: "dstW") ?? 0,
            ADHeight:SharedDefaults.group?.integer(forKey: "dstH") ?? 0,
            // 控制輸出畫布寬高
            ODWidth:SharedDefaults.group?.integer(forKey: "odstW") ?? 0,
            ODHeight:SharedDefaults.group?.integer(forKey: "odstH") ?? 0,
            streamFramePolicy: SharedDefaults.group?.string(forKey: StreamFramePolicy.storageKey)
                ?? StreamFramePolicy.standard.rawValue,
            audioSampleRate: StreamAudioSampleRate.load(
                from: SharedDefaults.group ?? .standard).sampleRate,
            audioChannels: StreamAudioChannels.load(
                from: SharedDefaults.group ?? .standard).channels,
            replayKitVideoBufferMB: VideoInputBufferSettings.load(
                from: SharedDefaults.group ?? .standard, source: .replayKit).budgetMB,
            replayKitVideoBufferDurationMS: VideoInputBufferSettings.load(
                from: SharedDefaults.group ?? .standard, source: .replayKit).durationMS,
            
            // 音訊音量
            AppVolume:(SharedDefaults.group?.object(forKey: "appVolume") as? Double) ?? 1.0,
            MicVolume:(SharedDefaults.group?.object(forKey: "micVolume") as? Double) ?? 1.0,

            AppVolumeAdd:(SharedDefaults.group?.object(forKey: "appAddVolume") as? Double) ?? 1.0,
            MicVolumeAdd:(SharedDefaults.group?.object(forKey: "micAddVolume") as? Double) ?? 1.0,
            // 音訊降噪 頻譜處理
            enableNoiseFix:SharedDefaults.group?.bool(forKey: "enableNoiseFix") ?? false,

            // 音訊回音消除
            enableEchoFix:SharedDefaults.group?.bool(forKey: "enableEchoFix") ?? false,

             // 音訊自動增益
            enableAGCFix:SharedDefaults.group?.bool(forKey: "enableAGCFix") ?? false,
            // Metal 音訊降噪
            enableMetalAudio:SharedDefaults.group?.bool(forKey: "enableMetalAudio") ?? false,
            enableRTMPLog:SharedDefaults.group?.bool(forKey: "enableRTMPLog") ?? false
        )


    }

    func applyLogMode() {
        LogManager.shared.setMode(logMode)
    }

    


}

func updateLogFixState() {
    sendlog(message:"🔄 Log Enabled: \(RPConfig.shared.enableLog)")
}

func updateONLogFixState() {
    sendlog(message:"🔄 onLogPage: \(RPConfig.shared.onLogPage)")
}


func sendlog(title: String = "ReplyKit", message: String, flush: Bool = false) {
    guard RPConfig.shared.enableLog else {
        logger.debug("sendlog skipped: enableLog=\(RPConfig.shared.enableLog)")
        return
    }
    // 非側載且不在日誌頁時，跳過高頻框架日誌
    if !RPConfig.isSideload && !RPConfig.shared.onLogPage {
        if title.hasPrefix("[VFrame]") || title.hasPrefix("[AudioFRAME]") ||
           title.hasPrefix("[VProc]") || title.hasPrefix("[VHealth]") ||
           title.hasPrefix("[AHealth]") ||
           title.hasPrefix("BitRate統計") {
            return
        }
    }
    // 側載（或 onLogPage）時，合計高頻框架日誌為 summary，減少 dispatch 開銷
    if LogManager.batchedTitles.contains(where: { title.hasPrefix($0) }) {
        LogManager.shared.batcher.add(title: title, message: message)
        return
    }
    LogManager.shared.log(title: title, message: message, flushImmediately: flush && RPConfig.shared.onLogPage)
}



//MARK: CFPort 已停用 目前已由Socket為主

// final class ExtensionMessagePort {
//     static let shared = ExtensionMessagePort()

//     private var localPort: CFMessagePort?
//     private var remotePort: CFMessagePort?

//     var endP : CFString?

//     private init() {
//         setupReceiver()
//     }

//     func teardown() {

//         if let lp = localPort {
//             CFMessagePortInvalidate(lp)
//             localPort = nil
//         }

//         if let rp = remotePort {
//             CFMessagePortInvalidate(rp)
//             remotePort = nil
//         }

//         endP = nil

//         LogManager.shared.log(message: "🧹 Extension CFMessagePort 停用")
//     }

//     private func setupReceiver() {

//         teardown()


//         var context = CFMessagePortContext(
//             version: 0,
//             info: UnsafeMutableRawPointer(Unmanaged.passRetained(self).toOpaque()),
//             retain: { info in
//                 let unmanaged = Unmanaged<ExtensionMessagePort>.fromOpaque(info!)
//                 _ = unmanaged.retain()
//                 return info
//             },
//             release: { info in
//                 Unmanaged<ExtensionMessagePort>.fromOpaque(info!).release()
//             },
//             copyDescription: nil

//         )

//         let callback: CFMessagePortCallBack = { port, msgid, cfData, info -> Unmanaged<CFData>? in

//             if let data = cfData as Data?,
//                let obj = try? JSONSerialization.jsonObject(with: data),
//                let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]),
//                let str = String(data: pretty, encoding: .utf8) {

//                 LogManager.shared
//                     .log(message:"📨 Extension 收到來自 App 的訊息:\n\(str)")

//             } else {
//                 LogManager.shared
//                     .log(message:"📨 Extension Not Get 來自 App 的訊息")


//             }
//             return nil
//         }

//         guard let lp = CFMessagePortCreateLocal(
//             nil,
//             "group.nuclear.liveAPP.ExtPort" as CFString,
//             callback,
//             &context,
//             nil
//         ) else {
//             LogManager.shared.log(message: "❌ Extension Port 建立失敗")
//             return
//         }

//         localPort = lp
//         endP = CFMessagePortGetName(lp)

//         if let localPort {
//             let rl = CFMessagePortCreateRunLoopSource(nil, localPort, 0)
//             CFRunLoopAddSource(CFRunLoopGetMain(), rl, .defaultMode)
//         }

//         LogManager.shared
//             .log(message:"Port Add Ext \(String(describing: endP))")
//     }

//     func connectToApp() {
//         disconnectFromApp()
        
//         guard let rp = CFMessagePortCreateRemote(
//             nil,
//             "group.nuclear.liveAPP.AppPort" as CFString
//         ) else {
//             LogManager.shared.log(message: "❌ 無法連接 App Port")
//             return
//         }

//         remotePort = rp

//         LogManager.shared
//             .log(message:"App連接建立!")
//         ExtensionMessagePort.shared.send(toApp: ["test":"ok"])

//     }

//     func disconnectFromApp() {
//         if remotePort != nil {
//             CFMessagePortInvalidate(remotePort)
//             remotePort = nil
//             LogManager.shared.log(message: "App連接已取消")
//         }
//     }

//     func send(toApp dict: [String: Any]) {
//         guard
//             let remote = remotePort,
//             let data = try? JSONSerialization.data(withJSONObject: dict)
//         else { return }

//         let status = CFMessagePortSendRequest(
//             remote,
//             100,
//             data as CFData,
//             1,
//             1,
//             nil,
//             nil
//         )

//         if status != kCFMessagePortSuccess {
//             LogManager.shared.log(message: "❌ Send 失敗 \(status)，斷線")
//             disconnectFromApp()
//         }

//     }

// }


// MARK:日誌內容保護StreamKey不全顯示
func fixlogSafeKey(_ str:String) -> String{
    var g = str
    let replaceCount = min(5, g.count)
    let endIndex = g.index(g.endIndex, offsetBy: -replaceCount)
    let prefix = String(g[..<endIndex])

    // 保留前 (replaceCount - 2) 個字，再補 "00"
    if replaceCount > 2 {
        let startOfReplace = g.index(g.endIndex, offsetBy: -replaceCount)
        let midEnd = g.index(g.endIndex, offsetBy: -2)
        let middle = g[startOfReplace..<midEnd]
        g = prefix + middle + "00"
    } else {
        // 如果總長小於等於2，就全部換成0
        g = String(repeating: "0", count: g.count)
    }

    return g
}


