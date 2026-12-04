import Foundation
#if os(iOS)
import Darwin
import UIKit
#endif

/// 週期把記憶體明細寫入日誌，用來定位 footprint 成長的時間；無法單憑分類判定持有物件。
///
/// 只讀取 `DeviceInfo.memoryBreakdown`（單次 `task_vm_info`）與幾個已知會累積的計數器，
/// 維護比較基準但不改動擷取狀態；用於追查像「廣播中 footprint 持續爬升」這類問題。
///
/// 欄位：
/// - footprint：jetsam 真正採計的實際佔用（該看的數字）。
/// - internal／compressed：獨立的 VM 分類，不能直接相加視為 footprint。
/// - external：外部映射分類，不能單憑此欄位推算其對 footprint 的貢獻。
/// - reusable／purgeable：可重用／可清除頁。
/// - resident：實體駐留（含可回收），僅對照。
/// - avail：距 jetsam 上限的可用量（`os_proc_available_memory`）。
/// - urlCacheMem/Disk：`URLCache.shared` 記憶體／磁碟用量。
final class MemorySampler {
    static let shared = MemorySampler()

    private let queue = DispatchQueue(label: "com.nuclear.liveAPP.memorySampler", qos: .utility)
    private var timer: DispatchSourceTimer?

    private init() {}

    /// 在生命週期邊界取樣，與週期日誌使用同一條序列佇列。
    func checkpoint(_ reason: String) {
        queue.async { [weak self] in self?.sample(reason: reason) }
    }

    /// 開始週期取樣；重複呼叫安全（已啟動則忽略）。
    func start(interval: TimeInterval = 30) {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(5))
            t.setEventHandler { [weak self] in self?.sample() }
            self.timer = t
            t.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    private func sample(reason: String = "periodic") {
        let m = DeviceInfo.memoryBreakdown
        let url = URLCache.shared
        let logBuffer = LogBuffer.shared.stats
        let pressure = SystemPressureDiagnostics.summary()
        #if os(iOS)
        var mallocStats = malloc_statistics_t()
        malloc_zone_statistics(malloc_default_zone(), &mallocStats)
        let mallocInUse = Double(mallocStats.size_in_use) / 1_048_576
        let mallocAllocated = Double(mallocStats.size_allocated) / 1_048_576
        #else
        let mallocInUse = 0.0
        let mallocAllocated = 0.0
        #endif
        let line = String(
            format: "[Memory] footprint=%.1f internal=%.1f compressed=%.1f external=%.1f reusable=%.1f purgeable=%.1f resident=%.1f avail=%.1f | mallocInUse=%.1fMB mallocAllocated=%.1fMB logBuffer=%d/%dKB urlCacheMem=%.0fKB urlCacheDisk=%.0fKB",
            m.footprintMB, m.internalMB, m.compressedMB, m.externalMB, m.reusableMB,
            m.purgeableVolatileMB, m.residentMB, m.availableMB,
            mallocInUse, mallocAllocated, logBuffer.count, logBuffer.bytes / 1024,
            Double(url.currentMemoryUsage) / 1024, Double(url.currentDiskUsage) / 1024
        )
        sendlog(message: line)
        #if os(iOS)
        // UI 狀態在 MainActor 讀取，不從背景佇列讀取 ObservableObject。
        Task { @MainActor in
            let capture = CaptureCoordinator.shared
            let pip = PIPService.diagnosticInstance?.resourceDiagnosticSummary ?? "pip=notInitialized"
            let tts = TTSService.diagnosticInstance?.resourceDiagnosticSummary ?? "tts=notInitialized"
            let appState: String
            switch UIApplication.shared.applicationState {
            case .active: appState = "active"
            case .inactive: appState = "inactive"
            case .background: appState = "background"
            @unknown default: appState = "unknown"
            }
            let logUI = LogModel.current?.stats
            let avLag = AVLagModel.shared.stats
            let streamHistory = StreamDiagnosticsModel.shared.history.values.reduce(0) { $0 + $1.count }
            let comparison = IdleMemoryComparison.shared.observe(
                footprint: m.footprintMB, captureBusy: capture.isBusy,
                replayLive: !LPConfig.shared.StreamEnded, reason: reason)
            sendlog(message: "[IdleResources] reason=\(reason) \(comparison) uptime=\(Int(ProcessInfo.processInfo.systemUptime)) \(pressure) app=\(appState) footprintMB=\(String(format: "%.1f", m.footprintMB)) caches{logUI=\(logUI?.count ?? 0)/\((logUI?.bytes ?? 0) / 1024)KB avLag=\(avLag.count)/\(avLag.bytes / 1024)KB streamHistory=\(streamHistory)} \(capture.resourceDiagnosticSummary) \(pip) \(tts) replayKitStatusIsLive=\(!LPConfig.shared.StreamEnded) statusIsNotProcessProof=true")
        }
        #endif
    }
}

/// 在主 actor 維護本程序基準；沿用採樣，不增加背景執行或定時器。
///
/// `coldIdleBaselineMB` 是啟動滿 60 秒後的 idle 基準；`warmIdleBaselineMB`
/// 是每次進入擷取前、已在前景或背景穩定採樣過的最近 idle footprint。
/// 後者包含 DeviceInfo／Settings／Audio／PiP 等 UI 常駐成本，不能用前者解釋
/// 開播前的 100 MB。
@MainActor
final class IdleMemoryComparison {
    static let shared = IdleMemoryComparison()
    private let processID = UUID()
    private let startedAt: TimeInterval

    init(startedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) { self.startedAt = startedAt }
    private var everBusy = false
    private var wasBusy = false
    private var baseline: Double?
    private var firstFootprint: Double?
    private var preCaptureFootprint: Double?
    private var warmIdleFootprint: Double?
    private var lastIdleFootprint: Double?
    private var hasSettledIdle = false
    private var lastBusyFootprint: Double?
    private var stoppedAt: TimeInterval?
    private var milestones: Set<Int> = []

    /// 本程序擷取前滿 60 秒建立主 App 基準；不使用持久化的 ReplayKit 狀態判定本程序活動。
    /// ReplayKit 僅是最後已知狀態，不能以此證明擴展程序已結束。
    func observe(footprint: Double, captureBusy: Bool, replayLive: Bool, reason: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String {
        if firstFootprint == nil { firstFootprint = footprint }
        let busy = captureBusy
        if !busy, reason != "app.start" { hasSettledIdle = true }
        if busy && !wasBusy {
            warmIdleFootprint = hasSettledIdle ? lastIdleFootprint : nil
        }
        if busy && !everBusy { preCaptureFootprint = lastIdleFootprint }
        if busy {
            everBusy = true
            lastBusyFootprint = footprint
            stoppedAt = nil
            milestones = []
        } else {
            lastIdleFootprint = footprint
            if !everBusy && baseline == nil && now - startedAt >= 60 { baseline = footprint }
            if wasBusy { stoppedAt = now }
        }
        wasBusy = busy
        let elapsed = stoppedAt.map { now - $0 }
        let due = [30, 60, 120, 300].filter { !milestones.contains($0) && (elapsed ?? -1) >= Double($0) }
        milestones.formUnion(due)
        // 超過時點 45 秒才恢復採樣時，不把目前值冒充成當時的量測。
        let missed = due.filter { (elapsed ?? 0) - Double($0) > 45 }
        let observed = due.filter { !missed.contains($0) }
        func number(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "unknown" }
        return "process=\(processID) everObservedCapture=\(everBusy) coldIdleBaselineMB=\(number(baseline)) deltaBaselineMB=\(number(baseline.map { footprint - $0 })) warmIdleBaselineMB=\(number(warmIdleFootprint)) deltaWarmIdleMB=\(number(warmIdleFootprint.map { footprint - $0 })) stopElapsedSeconds=\(number(elapsed)) deltaLastBusyMB=\(number(elapsed == nil ? nil : lastBusyFootprint.map { footprint - $0 })) reachedStopSeconds=\(observed) missedStopSeconds=\(missed) baselineScope=mainAppProcess firstSampleMB=\(number(firstFootprint)) preCaptureSampleMB=\(number(preCaptureFootprint)) replayLastKnownLive=\(replayLive)"
    }
}

/// 停止與記憶體警告共用的非關鍵快取釋放；不刪除檔案日誌。
enum MemoryRelief {
    @MainActor
    static func releaseNonCritical(reason: String) {
        let before = DeviceInfo.memoryBreakdown.footprintMB
        PIPService.shared.releaseNonCriticalMemory()
        LogBuffer.shared.trimForMemoryPressure()
        LogModel.current?.trimForMemoryPressure()
        if reason == "memory.warning" {
            AVLagModel.shared.trimForMemoryPressure()
            URLCache.shared.removeAllCachedResponses()
        }
        let after = DeviceInfo.memoryBreakdown.footprintMB
        sendlog(message: "[MemoryRelief] reason=\(reason) footprintBefore=\(String(format: "%.1f", before)) footprintAfter=\(String(format: "%.1f", after))")
    }
}
