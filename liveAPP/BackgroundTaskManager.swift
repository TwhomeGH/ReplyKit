import Foundation
#if os(iOS)
import BackgroundTasks
import UIKit
#endif

final class BackgroundTaskManager {
    static let shared = BackgroundTaskManager()

    private static let refreshQueue = DispatchQueue(label: "com.nuclear.liveAPP.bgtask.refresh", qos: .utility)

    private let socketKeepAliveTaskID = "com.nuclear.liveAPP.socket.keepalive"
    #if os(iOS)
    private var socketBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var socketHandshakeTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif

    private init() {}

    private final class CompletionState: @unchecked Sendable {
        private let lock = NSLock()
        private var completed = false

        func markCompleted() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !completed else { return false }
            completed = true
            return true
        }
    }

    func registerTasks() {
        #if os(iOS)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: socketKeepAliveTaskID, using: Self.refreshQueue) { task in
            guard let refreshTask = task as? BGAppRefreshTask else { return }
            self.handleSocketRefreshTask(refreshTask)
        }
        #endif
    }

    func scheduleSocketRefresh() {
        #if os(iOS)
        guard !PIPService.shared.isPiPActive else {
            sendlog(message: "PiP 活躍中，跳過 BGTask 排程（PiP 已保活）")
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: socketKeepAliveTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            sendlog(message: "已排程 BGTaskScheduler socket refresh")
        } catch {
            sendlog(message: "BGTaskScheduler 排程失敗: \(error)")
        }
        #endif
    }

    func beginSocketBackgroundWindow() {
        #if os(iOS)
        guard !PIPService.shared.isPiPActive else {
            sendlog(message: "PiP 活躍中，跳過 bgTask")
            return
        }
        endSocketBackgroundWindow()
        socketBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "SocketServerGraceWindow") { [weak self] in
            sendlog(message: "Socket background window 到期")
            self?.endSocketBackgroundWindow()
        }
        sendlog(message: "Socket background window 已啟動 id:\(socketBackgroundTaskID.rawValue)")
        #endif
    }

    func endSocketBackgroundWindow() {
        #if os(iOS)
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.endSocketBackgroundWindow()
            }
            return
        }
        guard socketBackgroundTaskID != .invalid else { return }
        let taskID = socketBackgroundTaskID
        socketBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
        sendlog(message: "Socket background window 已結束 id:\(taskID.rawValue)")
        #endif
    }

    /// 按下直播後保留主 App 到 extension 完成第一次 socket 連線。
    /// 這是短暫的握手窗口，不是長時間背景保活。
    func beginSocketHandshakeWindow(timeout: TimeInterval = 30) {
        #if os(iOS)
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.beginSocketHandshakeWindow(timeout: timeout)
            }
            return
        }
        endSocketHandshakeWindow(reason: "restart")
        socketHandshakeTaskID = UIApplication.shared.beginBackgroundTask(withName: "SocketHandshakeWindow") { [weak self] in
            sendlog(message: "[SocketHandshake] backgroundTask expired")
            self?.endSocketHandshakeWindow(reason: "expired")
        }
        sendlog(message: "[SocketHandshake] backgroundTask=granted id=\(socketHandshakeTaskID.rawValue) timeout=\(Int(timeout))s")

        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.endSocketHandshakeWindow(reason: "timeout")
        }
        #endif
    }

    func endSocketHandshakeWindow(reason: String = "manual") {
        #if os(iOS)
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.endSocketHandshakeWindow(reason: reason)
            }
            return
        }
        guard socketHandshakeTaskID != .invalid else { return }
        let taskID = socketHandshakeTaskID
        socketHandshakeTaskID = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
        sendlog(message: "[SocketHandshake] backgroundTask ended reason=\(reason) id=\(taskID.rawValue)")
        #endif
    }

    func cancelAll() {
        #if os(iOS)
        BGTaskScheduler.shared.cancelAllTaskRequests()
        endSocketBackgroundWindow()
        endSocketHandshakeWindow(reason: "cancelAll")
        #endif
    }

    #if os(iOS)
    private func handleSocketRefreshTask(_ task: BGAppRefreshTask) {
        sendlog(message: "BGTaskScheduler socket refresh 開始執行")

        // BGTaskScheduler 是機會型喚醒，不保證準時或長時間保活。
        scheduleSocketRefresh()

        // 確保 listener 活著，對已連線 client 發 keepalive 確認通道正常
        let server = SocketServer.shared
        server.start()
        Task {
            let alive = await server.probeListener()
            guard !alive else { return }
            await server.restartListener(reason: "bgtaskProbeFailed")
        }
        server.sendKeepalive()

        let completionState = CompletionState()

        task.expirationHandler = {
            guard completionState.markCompleted() else { return }
            sendlog(message: "BGTaskScheduler socket refresh 到期")
            task.setTaskCompleted(success: false)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            guard completionState.markCompleted() else { return }
            task.setTaskCompleted(success: true)
            sendlog(message: "BGTaskScheduler socket refresh 完成")
        }
    }
    #endif
}
