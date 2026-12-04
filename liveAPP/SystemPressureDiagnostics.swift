import Foundation
#if os(iOS)
import Darwin
import UIKit
#endif

/// 只讀取系統壓力訊號的診斷摘要；不參與擷取、編碼或錄影決策。
///
/// 這不是 CPU 使用率：`load` 是系統 run-queue 的 1/5/15 分鐘平均，
/// 用來分辨「目前工作量高」與「單一管線自己的計數器」。熱狀態則直接
/// 反映 iOS 的 thermal pressure，避免把散熱降頻誤判成 socket／queue 問題。
enum SystemPressureDiagnostics {
    /// 單行摘要，供 `[IdleResources]` 與手動 checkpoint 共用。
    static func summary() -> String {
        "thermal=\(thermalLabel) lowPower=\(lowPowerLabel) load=\(loadAverageText)"
    }

    /// `ProcessInfo.thermalState` 的可讀名稱。
    static var thermalLabel: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// 低耗電模式會降低背景工作與 GPU 優先級，必須和一般負載分開看。
    static var lowPowerLabel: String {
        ProcessInfo.processInfo.isLowPowerModeEnabled ? "true" : "false"
    }

    /// 系統 1/5/15 分鐘 load average；取不到時回 unknown，不補成 0。
    static var loadAverageText: String {
        var values = [Double](repeating: 0, count: 3)
        let count = values.withUnsafeMutableBufferPointer { buffer in
            getloadavg(buffer.baseAddress, 3)
        }
        guard count == 3 else { return "unknown" }
        return values.map { String(format: "%.2f", $0) }.joined(separator: "/")
    }
}

/// 在主執行緒排一個低頻心跳；若主執行緒被長時間佔住，下一次 tick 會晚到，
/// 可直接看到 `gap`。超過上限視為 App 背景暫停，不當成主執行緒卡死。
final class MainThreadWatchdog {
    static let shared = MainThreadWatchdog()

    private var timer: DispatchSourceTimer?
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private static let interval: TimeInterval = 1
    private static let minimumStall: TimeInterval = 2
    /// 背景暫停可能長達數分鐘；超過此值不記錄為 stall。
    private static let maximumStall: TimeInterval = 30

    private init() {}

    /// 重複呼叫安全；必須在 MainActor／主執行緒啟動。
    func start() {
        guard timer == nil else { return }
        lastTick = ProcessInfo.processInfo.systemUptime
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.interval,
                       repeating: Self.interval,
                       leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let gap = now - lastTick
        lastTick = now
        guard gap >= Self.minimumStall, gap <= Self.maximumStall else { return }
        let appState: String
        #if os(iOS)
        switch UIApplication.shared.applicationState {
        case .active: appState = "active"
        case .inactive: appState = "inactive"
        case .background: appState = "background"
        @unknown default: appState = "unknown"
        }
        #else
        appState = "unknown"
        #endif
        sendlog(message: "[MainThread] event=stall gap=\(String(format: "%.3f", gap)) app=\(appState) threshold=\(Int(Self.minimumStall))")
    }
}
