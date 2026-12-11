//
//  Socket.swift
//  liveAPP
//
//  Created by user on 2025/11/3.
//

import Foundation
import Network


extension NWListener.State {
    var stateString: String {
        switch self {
        case .setup:
            return "setup"
        case .waiting(let error):
            return "waiting (\(error))"
        case .ready:
            return "ready"
        case .failed(let error):
            return "failed (\(error))"
        case .cancelled:
            return "cancelled"
        @unknown default:
            return "unknown"
        }
    }
}


extension Notification.Name {
    static let didReceiveSettings = Notification.Name("didReceiveSettings")
}

extension SocketClient.JSONValue {
    var rawValue: Any? {
        switch self {
        case .string(let v): return v
        case .int(let v): return v
        case .double(let v): return v
        case .bool(let v): return v
        case .object(let v):
            return v.mapValues { $0.rawValue }
        case .array(let v):
            return v.map { $0.rawValue }
        case .null:
            return nil
        }
    }
}


enum TimeoutError: Error {
    case timedOut
}

private struct VideoHealthPayload: Encodable {
    var type: String { "videoHealth" }
    let status: String
    let inputFPSMin: Double
    let inputFPSAvg: Double
    let inputFPSMax: Double
    let processedFPSMin: Double
    let processedFPSAvg: Double
    let processedFPSMax: Double
    let droppedFPSAvg: Double
    let latencyAvg: Double
    let latencyMax: Double
    let latencyP95: Double
    let timeoutDelta: Int

    enum CodingKeys: String, CodingKey {
        case type
        case status
        case inputFPSMin
        case inputFPSAvg
        case inputFPSMax
        case processedFPSMin
        case processedFPSAvg
        case processedFPSMax
        case droppedFPSAvg
        case latencyAvg
        case latencyMax
        case latencyP95
        case timeoutDelta
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(status, forKey: .status)
        try container.encode(inputFPSMin, forKey: .inputFPSMin)
        try container.encode(inputFPSAvg, forKey: .inputFPSAvg)
        try container.encode(inputFPSMax, forKey: .inputFPSMax)
        try container.encode(processedFPSMin, forKey: .processedFPSMin)
        try container.encode(processedFPSAvg, forKey: .processedFPSAvg)
        try container.encode(processedFPSMax, forKey: .processedFPSMax)
        try container.encode(droppedFPSAvg, forKey: .droppedFPSAvg)
        try container.encode(latencyAvg, forKey: .latencyAvg)
        try container.encode(latencyMax, forKey: .latencyMax)
        try container.encode(latencyP95, forKey: .latencyP95)
        try container.encode(timeoutDelta, forKey: .timeoutDelta)
    }
}

private struct AudioHealthPayload: Encodable {
    var type: String { "audioHealth" }
    let status: String
    let appInputFPSMin: Double
    let appInputFPSAvg: Double
    let appInputFPSMax: Double
    let micInputFPSMin: Double
    let micInputFPSAvg: Double
    let micInputFPSMax: Double
    let appGapMaxMs: Double
    let alignDroppedPerSec: Double
    let alignInsertedPerSec: Double
    let alignFirePerSec: Double
    let alignDiffMaxSamples: Double
    let skipInsertedPerSec: Double
    let overflowDroppedPerSec: Double
    let resampleNoDataPerSec: Double
    let mixerOutputFPS: Double
    let appRMS: Double
    let micRMS: Double
    let outChannels: Int
    let outCh0RMS: Double
    let outCh1RMS: Double

    enum CodingKeys: String, CodingKey {
        case type
        case status
        case appInputFPSMin
        case appInputFPSAvg
        case appInputFPSMax
        case micInputFPSMin
        case micInputFPSAvg
        case micInputFPSMax
        case appGapMaxMs
        case alignDroppedPerSec
        case alignInsertedPerSec
        case alignFirePerSec
        case alignDiffMaxSamples
        case skipInsertedPerSec
        case overflowDroppedPerSec
        case resampleNoDataPerSec
        case mixerOutputFPS
        case appRMS
        case micRMS
        case outChannels
        case outCh0RMS
        case outCh1RMS
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(status, forKey: .status)
        try container.encode(appInputFPSMin, forKey: .appInputFPSMin)
        try container.encode(appInputFPSAvg, forKey: .appInputFPSAvg)
        try container.encode(appInputFPSMax, forKey: .appInputFPSMax)
        try container.encode(micInputFPSMin, forKey: .micInputFPSMin)
        try container.encode(micInputFPSAvg, forKey: .micInputFPSAvg)
        try container.encode(micInputFPSMax, forKey: .micInputFPSMax)
        try container.encode(appGapMaxMs, forKey: .appGapMaxMs)
        try container.encode(alignDroppedPerSec, forKey: .alignDroppedPerSec)
        try container.encode(alignInsertedPerSec, forKey: .alignInsertedPerSec)
        try container.encode(alignFirePerSec, forKey: .alignFirePerSec)
        try container.encode(alignDiffMaxSamples, forKey: .alignDiffMaxSamples)
        try container.encode(skipInsertedPerSec, forKey: .skipInsertedPerSec)
        try container.encode(overflowDroppedPerSec, forKey: .overflowDroppedPerSec)
        try container.encode(resampleNoDataPerSec, forKey: .resampleNoDataPerSec)
        try container.encode(mixerOutputFPS, forKey: .mixerOutputFPS)
        try container.encode(appRMS, forKey: .appRMS)
        try container.encode(micRMS, forKey: .micRMS)
        try container.encode(outChannels, forKey: .outChannels)
        try container.encode(outCh0RMS, forKey: .outCh0RMS)
        try container.encode(outCh1RMS, forKey: .outCh1RMS)
    }
}

func withTimeout<T>(
    _ seconds: TimeInterval,
    operation: @escaping () async throws -> T
) async throws -> T {

    try await withThrowingTaskGroup(of: T.self) { group in

        // 真正的 operation
        group.addTask {
            try await operation()
        }

        // timeout watchdog
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimeoutError.timedOut
        }

        let result = try await group.next()!
        group.cancelAll()
        return result
    }
}


class SocketClient : @unchecked Sendable {

    static let shared = SocketClient()

    private var isProcessingBatch = false
    private var didReceiveRTMPInBatch = false
    private var didReceiveLogConfigInBatch = false
    private var didReceiveOverlayConfigInBatch = false


    actor ContinuationStore {
        private var store: [String: CheckedContinuation<Any?, Error>] = [:]

        func insert(_ cont: CheckedContinuation<Any?, Error>, for key: String) -> Bool {
            if store[key] != nil { return false }
            store[key] = cont
            return true
        }

        func take(for key: String) -> CheckedContinuation<Any?, Error>? {
            return store.removeValue(forKey: key)
        }

        func cancelAll() {
            for (_, cont) in store {
                cont.resume(returning: nil)
            }
            store.removeAll()
        }
    }

    private let continuationStore = ContinuationStore()


    private var rtmpBatchContinuation: CheckedContinuation<Bool, Error>?

    private var rtmpContinuation: CheckedContinuation<Bool, Error>?

    private var logContinuation: CheckedContinuation<Bool, Error>?

    var onPageStateChanged: ((String, Any?) -> Void)?

    // 廣播 RTMP 配置套用後的音訊 DSP 設定（micGain, echoFix, noiseFix, agcFix, metalAudio）
    var onAudioConfigChanged: ((Float, Bool, Bool, Bool, Bool) -> Void)?

    private func dictionary<T: Encodable>(from payload: T) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(payload),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return nil
        }
        return dictionary
    }

    var latestAppVolume: Float = 0
    var latestMicVolume: Float = 0
    private var latestVolumeTimestamp: CFAbsoluteTime = 0

    func updateVolumeTimestamp() {
        latestVolumeTimestamp = CFAbsoluteTimeGetCurrent()
    }


    private var isConnection: Bool = false



    private var connection: NWConnection?

    private var readyContinuation: CheckedContinuation<Bool, Never>?

    private let queue = DispatchQueue(label: "SocketClientQueue")

    private var connectionCreationTime: Date?

    private let maxWaitTimeBeforeReconnect: TimeInterval = 2.0



    // MARK: - Batch Log Transport
    private var pendingBatchEntries: [String] = []
    private let maxBatchEntries = 50
    private let maxBatchBytes = 4096
    private var inFlightBatches = 0
    private let maxInflightBatches = 3
    private var batchTimer: DispatchSourceTimer?


    // 避免循環更新 UserDefaults
    private var isProcessingRemoteUpdate = false

    init() {
        
    }
    deinit {
        closeConnection()
    }

    
    // MARK: - 連線初始化
    func connect(host: String = "localhost" , port: UInt16 = SocketPortSettings.port) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self._connect(host: host, port: port)
        }
    }

    private func _connect(host: String, port: UInt16) {
        dispatchPrecondition(condition: .onQueue(queue))

        if let conn = connection {
            switch conn.state {
            case .ready:
                return
            case .preparing, .setup:
                return
            case .waiting:
                if let creationTime = connectionCreationTime,
                   Date().timeIntervalSince(creationTime) > maxWaitTimeBeforeReconnect {
                    logTo("Connection waiting \(Int(Date().timeIntervalSince(creationTime)))s, recreating...")
                    _closeConnection()
                } else {
                    return
                }
            case .failed, .cancelled:
                _closeConnection()
            @unknown default:
                _closeConnection()
            }
        }

        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        connectionCreationTime = Date()
        start()

        isConnection = false
        isProcessingBatch = false

    }

    func waitForReady(timeout: TimeInterval = 10.0) async -> Bool {
        let deadline = DispatchTime.now() + timeout
        repeat {
            switch connection?.state {
            case .ready: return true
            case .failed, .cancelled: return false
            case .none, .preparing, .waiting: break
            default: break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        } while DispatchTime.now() < deadline
        return false
    }

    func closeConnection() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self._closeConnection()
        }
    }

    private func _closeConnection() {
        dispatchPrecondition(condition: .onQueue(queue))

        isConnection = false
        isProcessingBatch = false

        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        connectionCreationTime = nil

        readyContinuation?.resume(returning: false)
        readyContinuation = nil

        rtmpContinuation?.resume(returning: false)
        rtmpContinuation = nil
        logContinuation?.resume(returning: false)
        logContinuation = nil
        rtmpBatchContinuation?.resume(returning: false)
        rtmpBatchContinuation = nil
        Task { await continuationStore.cancelAll() }

        stopBatchTimer()

        receiveBuffer.removeAll()
        receiveOffset = 0
        pendingBatchEntries.removeAll()
        inFlightBatches = 0

        self.logTo("SocketClient connection closed")

    }


    func start() {
        connection?.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
             case .ready:
                logTo("SocketClient connected")
                isConnection = true
                readyContinuation?.resume(returning: true)
                readyContinuation = nil
                startReceiveLoop()
             case .failed(let error):
                logTo("SocketClient failed: \(String(describing: error))")
                readyContinuation?.resume(returning: false)
                readyContinuation = nil
                cleanupConnection()
             case .cancelled:
                logTo("SocketClient cancelled")
                readyContinuation?.resume(returning: false)
                readyContinuation = nil
                cleanupConnection()
            default:
                break
            }
        }

        connection?.start(queue: queue)
    }

    private func cleanupConnection() {
        isConnection = false
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        connectionCreationTime = nil
        receiveBuffer.removeAll()
        receiveOffset = 0
    }





    // MARK: - 發送
    func requestAllSettings() {

        logTo("嘗試請求設定Socket")
        let payload: [String: Any] = ["type": "requestSettings"]
        sendPayload(payload)
    }

    func requestSet(for key: String, type: String) async throws -> Any? {

        connect()
        guard await waitForReady() else {
            return nil
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in

            Task {
                let inserted = await continuationStore.insert(continuation, for: key)

                if !inserted {
                    continuation.resume(returning: nil)
                    return
                }


                let payload: [String: Any] = [
                    "type": "UPSet",
                    "key": key,
                    "ValueType": type
                ]
                self.sendPayload(payload)
            }



        }

    }

//    func requestSet(for key:String, type:String,completion: @escaping (Any?) -> Void) {
//
//
//        logTo("嘗試請求特定設定Socket")
//
//        let payload: [String: Any] = [
//            "type": "UPSet",
//            "key": key,
//            "ValueType":type
//        ]
//        sendPayload(payload)
//
//    }




    func requestRTMPKEYAndLog(timeout: TimeInterval = 15.0) async -> Bool {
        do {
            return try await withTimeout(timeout) {
                try await self._requestRTMPKEYAndLog()
            }
        } catch TimeoutError.timedOut {
            logger.debug("RTMPKEY timeout")
            cancelPendingRTMPBatch()
            return false
        } catch {
            logger.debug("RTMPKEY error: \(error)")
            cancelPendingRTMPBatch()

            return false
        }
    }

    private func _requestRTMPKEYAndLog() async throws -> Bool {

        // 自動連線（on-demand）
        connect()
        let ready = await waitForReady()
        guard ready else {
            throw TimeoutError.timedOut
        }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Bool, Error>) in

                    guard self.rtmpBatchContinuation == nil else {
                        cont.resume(returning: false) // 已有 pending request，直接返回
                        return
                    }

                    self.rtmpBatchContinuation = cont
                    self.isProcessingBatch = true
                    self.didReceiveRTMPInBatch = false
                    self.didReceiveLogConfigInBatch = false
                    self.didReceiveOverlayConfigInBatch = false

                    let payload: [String: Any] = [
                        "type": "batch",
                        "requests": ["requestRTMP", "logConfig", "requestOverlayConfig"]

                    ]
                    self.sendPayload(payload)


            }


    }



    // func requestRTMPKEYAndLog(timeout: TimeInterval = 5.0) async -> Bool {
    //     do {
    //         return try await withTimeout(timeout) {
    //             try await self._requestRTMPKEYAndLog()
    //         }
    //     } catch TimeoutError.timedOut {
    //         logger.debug("RTMPKEY timeout")
    //         return false
    //     } catch {
    //         logger.debug("RTMPKEY error: \(error)")

    //         return false
    //     }
    // }

    // private func _requestRTMPKEYAndLog() async throws -> Bool {


    //     return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Bool, Error>) in

    //                 guard self.rtmpBatchContinuation == nil else {
    //                     cont.resume(returning: false) // 已有 pending request，直接返回
    //                     return
    //                 }

    //                 self.rtmpBatchContinuation = cont

    //                 let payload: [String: Any] = [
    //                     "type": "batch",
    //                     "requests": ["requestRTMP", "logConfig"]

    //                 ]
    //                 self.sendPayload(payload)


    //         }


    // }


    // MARK: - 發送

    func requestRTMPKEY(timeout: TimeInterval = 15.0) async -> Bool {
        do {
            return try await withTimeout(timeout) {
                try await self._requestRTMPKEY()
            }
        } catch TimeoutError.timedOut {
            logger.debug("RTMPKEY timeout")
            cancelPendingRTMP()
        
            return false
        } catch {
            logger.debug("RTMPKEY error: \(error)")
            cancelPendingRTMP()

            return false
        }
    }

    private func _requestRTMPKEY() async throws -> Bool {

        connect()
        let ready = await waitForReady()
        guard ready else { throw TimeoutError.timedOut }
   

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Bool, Error>) in

                    guard self.rtmpContinuation == nil else {
                        cont.resume(returning: false) // 已有 pending request，直接返回
                        return
                    }

                    self.rtmpContinuation = cont


                    let payload: [String: Any] = ["type": "requestRTMP"]
                    self.sendPayload(payload)

                    


            }


    }

    func requestLogConfig(timeout: TimeInterval = 15.0) async -> Bool {
        do {
            return try await withTimeout(timeout) {
                try await self._requestLogConfig()
            }
        } catch TimeoutError.timedOut {
            logger.debug("LogConfig timeout")
            cancelPendingLog()

            return false
        } catch {
            logger.debug("LogConfig error: \(error)")
            cancelPendingLog()
            return false
        }
    }

    func _requestLogConfig() async throws -> Bool {

        connect()
        let ready = await waitForReady()
        guard ready else { throw TimeoutError.timedOut }

        return try await withCheckedThrowingContinuation { cont in

                // 如果已經有 pending request，直接回 false
                guard self.logContinuation == nil else {
                    cont.resume(returning: false)
                    return
                }


                self.logContinuation = cont

                let payload: [String: Any] = ["type": "logConfig"]
                self.sendPayload(payload)






        }

    }




    func sendStreamEnd() {
        let payload: [String: Any] = [
            "type": "Ended",
            "Message": "StreamEnded"
        ]

        queue.async { [weak self] in
            guard let self = self else { return }

            self._connect(host: "localhost", port: SocketPortSettings.port)

            let group = DispatchGroup()
            group.enter()

            self.sendPayload(payload) { _ in
                group.leave()
            }

            group.notify(queue: self.queue) {
                self._closeConnection()
            }
        }
    }

    // MARK: 負責發送當前音訊指標
    func sendAudioLive(appVol:Float = 1.0, micVol:Float = 1.0,persist:Bool = false) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.connection?.state != .ready {
                self._connect(host: "localhost", port: SocketPortSettings.port)
                // 每次呼叫時如果沒有連線時 自動嘗試1次連線
            }
            guard self.connection?.state == .ready else { return }
            let payload: [String: Any] = [
                "type": "audioLive",
                "appVol": appVol,
                "micVol": micVol,
                "persist":persist
            ]
            self.sendPayload(payload)
        }
    }

    func sendVideoHealth(status: String,
                         inputFPSMin: Double,
                         inputFPSAvg: Double,
                         inputFPSMax: Double,
                         processedFPSMin: Double,
                         processedFPSAvg: Double,
                         processedFPSMax: Double,
                         droppedFPSAvg: Double,
                         latencyAvg: Double,
                         latencyMax: Double,
                         latencyP95: Double,
                         timeoutDelta: UInt64) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.connection?.state == .ready else { return }
            let payload = VideoHealthPayload(
                status: status,
                inputFPSMin: inputFPSMin,
                inputFPSAvg: inputFPSAvg,
                inputFPSMax: inputFPSMax,
                processedFPSMin: processedFPSMin,
                processedFPSAvg: processedFPSAvg,
                processedFPSMax: processedFPSMax,
                droppedFPSAvg: droppedFPSAvg,
                latencyAvg: latencyAvg,
                latencyMax: latencyMax,
                latencyP95: latencyP95,
                timeoutDelta: Int(timeoutDelta)
            )
            guard let dictionary = self.dictionary(from: payload) else { return }
            self.sendPayload(dictionary)
        }
    }

    func sendAudioHealth(status: String,
                         appInputFPSMin: Double,
                         appInputFPSAvg: Double,
                         appInputFPSMax: Double,
                         micInputFPSMin: Double,
                         micInputFPSAvg: Double,
                         micInputFPSMax: Double,
                         appGapMaxMs: Double,
                         alignDroppedPerSec: Double,
                         alignInsertedPerSec: Double,
                         alignFirePerSec: Double,
                         alignDiffMaxSamples: Double,
                         skipInsertedPerSec: Double,
                         overflowDroppedPerSec: Double,
                         resampleNoDataPerSec: Double,
                         mixerOutputFPS: Double,
                         appRMS: Double,
                         micRMS: Double,
                         outChannels: Int,
                         outCh0RMS: Double,
                         outCh1RMS: Double) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.connection?.state == .ready else { return }
            let payload = AudioHealthPayload(
                status: status,
                appInputFPSMin: appInputFPSMin,
                appInputFPSAvg: appInputFPSAvg,
                appInputFPSMax: appInputFPSMax,
                micInputFPSMin: micInputFPSMin,
                micInputFPSAvg: micInputFPSAvg,
                micInputFPSMax: micInputFPSMax,
                appGapMaxMs: appGapMaxMs,
                alignDroppedPerSec: alignDroppedPerSec,
                alignInsertedPerSec: alignInsertedPerSec,
                alignFirePerSec: alignFirePerSec,
                alignDiffMaxSamples: alignDiffMaxSamples,
                skipInsertedPerSec: skipInsertedPerSec,
                overflowDroppedPerSec: overflowDroppedPerSec,
                resampleNoDataPerSec: resampleNoDataPerSec,
                mixerOutputFPS: mixerOutputFPS,
                appRMS: appRMS,
                micRMS: micRMS,
                outChannels: outChannels,
                outCh0RMS: outCh0RMS,
                outCh1RMS: outCh1RMS
            )
            guard let dictionary = self.dictionary(from: payload) else { return }
            self.sendPayload(dictionary)
        }
    }

    func sendSettings(key: String, value: Any) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.connection?.state != .ready {
                self._connect(host: "localhost", port: SocketPortSettings.port)
            }
            let payload: [String: Any] = [
                "type": "settings",
                "key": key,
                "value": self.safeJSONValue(value)
            ]
            self.sendPayload(payload)
        }
    }

    func sendLog(title: String = "ReplyKitE_Sokcet", message: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.connection?.state == .ready else {
                return
            }
            self._sendLogPayload(title: title, message: message)
        }
    }

    // MARK: - Batch Log Transport
    private let maxPendingBytes = 1_048_576 // 1MB 記憶體安全上限

    func sendLogBatch(entries: [String], force: Bool = false) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.pendingBatchEntries.append(contentsOf: entries)
            self.trimToMemoryCap()
            self.checkBatch()
            if force {
                self.flushBatch()
            }
        }
    }

    func flushVolumeBatch() {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.inFlightBatches < self.maxInflightBatches else { return }
            if self.connection?.state != .ready {
                self._connect(host: "localhost", port: SocketPortSettings.port)
                return
            }
            self._sendBatch([])
        }
    }

    private func trimToMemoryCap() {
        var totalBytes = pendingBatchEntries.reduce(0) { $0 + $1.utf8.count }
        while totalBytes > maxPendingBytes, !pendingBatchEntries.isEmpty {
            let removed = pendingBatchEntries.removeFirst()
            totalBytes -= removed.utf8.count
        }
    }

    private func checkBatch() {
        let totalBytes = pendingBatchEntries.reduce(0) { $0 + $1.utf8.count }
        if pendingBatchEntries.count >= maxBatchEntries || totalBytes >= maxBatchBytes {
            flushBatch()
        }
        if pendingBatchEntries.isEmpty {
            stopBatchTimer()
        } else {
            startBatchTimer()
        }
    }

    private func flushBatch() {
        guard !pendingBatchEntries.isEmpty else { return }
        // 不限 inflight — 讓佇列自然成長，記憶體由 trimToMemoryCap 保護
        if connection?.state != .ready {
            _connect(host: "localhost", port: SocketPortSettings.port)
            return
        }

        if connection?.state != .ready {
            _connect(host: "localhost", port: SocketPortSettings.port)
            return
        }

        let entries = pendingBatchEntries
        pendingBatchEntries.removeAll()
        stopBatchTimer()
        _sendBatch(entries)
    }

    private func _sendBatch(_ entries: [String]) {
        inFlightBatches += 1
        let safeEntries = entries.filter { (try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed])) != nil }
        // let volAge = CFAbsoluteTimeGetCurrent() - latestVolumeTimestamp
        // let alive = volAge < 2.5

        
        // 持續送最後音量值
        
        let payload: [String: Any] = [
            "type": "logbatch",
            "entries": safeEntries,
            "appVol": latestAppVolume,
            "micVol": latestMicVolume
        ]
        sendPayload(payload) { [weak self] _ in
            guard let self = self else { return }
            self.queue.async {
                self.inFlightBatches -= 1
                self.checkBatch()
            }
        }
    }

    private func startBatchTimer() {
        guard batchTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.flushBatch()
        }
        timer.resume()
        batchTimer = timer
    }

    private func stopBatchTimer() {
        batchTimer?.cancel()
        batchTimer = nil
    }

    private let maxLogChunkBytes = 8192

    private func _sendLogPayload(title: String, message: String) {
        guard message.utf8.count > maxLogChunkBytes else {
            _sendSingleLog(title: title, message: message)
            return
        }
        var chunks: [String] = []
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false)
        var current = ""
        for line in lines {
            let candidate = current.isEmpty ? String(line) : current + "\n" + line
            if candidate.utf8.count > maxLogChunkBytes && !current.isEmpty {
                chunks.append(current)
                current = String(line)
            } else {
                current = candidate
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        for chunk in chunks {
            _sendSingleLog(title: title, message: chunk)
        }
    }

    private func _sendSingleLog(title: String, message: String) {
        let payload: [String: Any] = [
            "type": "log",
            "title": title,
            "message": message
        ]
        sendPayload(payload)
    }

    func logTo(_ message:String,flush:Bool = false){

        logger.debug("SocketDebug:\(message.count, privacy: .public) chars")

        sendlog(title:"ReplyKit_Socket",message: message,flush: flush)
    }






    func cancelPendingRTMP() {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let cont = self.rtmpContinuation else { return }
            self.logTo("取消RTMP請求")
            self.rtmpContinuation = nil
            cont.resume(returning: false)
            self._closeConnection()
        }
    }

    func cancelPendingLog() {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let cont = self.logContinuation else { return }
            self.logTo("取消LogConfig請求")
            self.logContinuation = nil
            self.isProcessingBatch = false
            cont.resume(returning: false)
            self._closeConnection()
        }
    }

    func cancelPendingRTMPBatch() {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let cont = self.rtmpBatchContinuation else { return }
            self.logTo("取消Batch請求")
            self.rtmpBatchContinuation = nil
            self.isProcessingBatch = false
            cont.resume(returning: false)
            self._closeConnection()
        }
    }






    // MARK: CallBack Payload
    private func sendPayload(_ payload: [String: Any], completion: ((NWError?) -> Void)? = nil) {
        guard let con = connection else {
            logger.debug("Socket可能沒上線!")
            completion?(nil)
            return
        }
        guard var data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            completion?(nil)
            return
        }
        data.append(0x0A)

        con.send(content: data, completion: .contentProcessed({ error in
            if let error = error {
                self.logTo("Socket Send error: \(error.localizedDescription)")
            }
            completion?(error)
        }))
    }

    // MARK: 公開供外部發送自定義訊息
    /// 診斷每五秒一筆；使用既有序列 queue，不排入可無限累積的歷史。
    func sendStreamDiagnostics(_ snapshot: StreamDiagnosticsSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        queue.async { [weak self] in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            self?.sendPayload(object)
        }
    }

    func sendPayload(_ payload: [String: Any]) {
        sendPayload(payload, completion: nil)
    }




    struct TypePayload: Codable {
        let type:String
    }

    struct RTMPConfig: Codable {
        let type: String
        let rtmpURL: String
        let rtmpKey: String

        let BitRate: Int
        let ChangeBit: Bool
        let isLowLatencyRateControlEnabled:Bool
        let allowFrameReordering:Bool
        let h264useCAVLC:Bool
        let vtSpeedPriority: Bool?
        let useEnhancedRTMP: Bool?
        let isOringinAudio:Bool?

        let h264level: String
        let videoCodec: String?
        let hevcLevel: String?
        let BitRateMode: Int
        let videoBuffer: Int

        let useBic : Bool

        let dstW: Int
        let dstH: Int

        let odstW: Int
        let odstH: Int

        let streamFramePolicy: String
        let streamAudioSampleRate: String
        let streamAudioChannels: String
        let replayKitVideoBufferMB: Int
        let replayKitVideoBufferDurationMS: Int


        let Rotate: Int
        let RotateOriginal: Bool

        let enableEchoFix: Bool
        let enableNoiseFix: Bool
        let enableAGCFix: Bool
        let enableMetalAudio: Bool

        let KeyFrameInterval: Int?
        let enableRTMPLog: Bool?

        let appVolume: Double
        let micVolume: Double
        let appVolumeAdd: Double
        let micVolumeAdd: Double

        enum CodingKeys: String, CodingKey {
            case type, rtmpURL, rtmpKey, BitRate, ChangeBit
            case isLowLatencyRateControlEnabled, allowFrameReordering, h264useCAVLC, vtSpeedPriority, useEnhancedRTMP, isOringinAudio
            case h264level, videoCodec, hevcLevel, BitRateMode, videoBuffer, useBic
            case dstW, dstH, odstW, odstH, streamFramePolicy, streamAudioSampleRate, streamAudioChannels, Rotate, RotateOriginal
            case replayKitVideoBufferMB, replayKitVideoBufferDurationMS
            case enableEchoFix, enableNoiseFix, enableAGCFix, enableMetalAudio
            case KeyFrameInterval, enableRTMPLog
            case appVolume, micVolume, appVolumeAdd, micVolumeAdd
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decodeIfPresent(String.self, forKey: .type) ?? "RTMP"
            rtmpURL = try c.decodeIfPresent(String.self, forKey: .rtmpURL) ?? "rtmp://192.168.0.102/live"
            rtmpKey = try c.decodeIfPresent(String.self, forKey: .rtmpKey) ?? "test"
            BitRate = try c.decodeIfPresent(Int.self, forKey: .BitRate) ?? StreamBitrateDefaults.defaultVideoBitrate
            ChangeBit = try c.decodeIfPresent(Bool.self, forKey: .ChangeBit) ?? false
            isLowLatencyRateControlEnabled = try c.decodeIfPresent(Bool.self, forKey: .isLowLatencyRateControlEnabled) ?? false
            allowFrameReordering = try c.decodeIfPresent(Bool.self, forKey: .allowFrameReordering) ?? false
            h264useCAVLC = try c.decodeIfPresent(Bool.self, forKey: .h264useCAVLC) ?? false
            vtSpeedPriority = try c.decodeIfPresent(Bool.self, forKey: .vtSpeedPriority)
            useEnhancedRTMP = try c.decodeIfPresent(Bool.self, forKey: .useEnhancedRTMP)
            isOringinAudio = try c.decodeIfPresent(Bool.self, forKey: .isOringinAudio)
            h264level = try c.decodeIfPresent(String.self, forKey: .h264level) ?? "AutoHigh"
            videoCodec = try c.decodeIfPresent(String.self, forKey: .videoCodec)
            hevcLevel = try c.decodeIfPresent(String.self, forKey: .hevcLevel)
            BitRateMode = min(try c.decodeIfPresent(Int.self, forKey: .BitRateMode) ?? 0, 2)
            videoBuffer = try c.decodeIfPresent(Int.self, forKey: .videoBuffer) ?? -1
            useBic = try c.decodeIfPresent(Bool.self, forKey: .useBic) ?? false
            dstW = try c.decodeIfPresent(Int.self, forKey: .dstW) ?? 0
            dstH = try c.decodeIfPresent(Int.self, forKey: .dstH) ?? 0
            odstW = try c.decodeIfPresent(Int.self, forKey: .odstW) ?? 0
            odstH = try c.decodeIfPresent(Int.self, forKey: .odstH) ?? 0
            streamFramePolicy = try c.decodeIfPresent(String.self, forKey: .streamFramePolicy)
                ?? StreamFramePolicy.standard.rawValue
            streamAudioSampleRate = try c.decodeIfPresent(String.self, forKey: .streamAudioSampleRate)
                ?? StreamAudioSampleRate.hz48000.rawValue
            streamAudioChannels = try c.decodeIfPresent(String.self, forKey: .streamAudioChannels)
                ?? StreamAudioChannels.stereo.rawValue
            replayKitVideoBufferMB = try c.decodeIfPresent(Int.self, forKey: .replayKitVideoBufferMB)
                ?? VideoInputBufferSettings.replayKitDefaultMB
            replayKitVideoBufferDurationMS = try c.decodeIfPresent(Int.self, forKey: .replayKitVideoBufferDurationMS)
                ?? VideoInputBufferSettings.replayKitDefaultDurationMS
            Rotate = try c.decodeIfPresent(Int.self, forKey: .Rotate) ?? 90
            RotateOriginal = try c.decodeIfPresent(Bool.self, forKey: .RotateOriginal) ?? false
            enableEchoFix = try c.decodeIfPresent(Bool.self, forKey: .enableEchoFix) ?? false
            enableNoiseFix = try c.decodeIfPresent(Bool.self, forKey: .enableNoiseFix) ?? false
            enableAGCFix = try c.decodeIfPresent(Bool.self, forKey: .enableAGCFix) ?? false
            enableMetalAudio = try c.decodeIfPresent(Bool.self, forKey: .enableMetalAudio) ?? false
            KeyFrameInterval = try c.decodeIfPresent(Int.self, forKey: .KeyFrameInterval)
            enableRTMPLog = try c.decodeIfPresent(Bool.self, forKey: .enableRTMPLog)
            appVolume = try c.decodeIfPresent(Double.self, forKey: .appVolume) ?? 1.0
            micVolume = try c.decodeIfPresent(Double.self, forKey: .micVolume) ?? 1.0
            appVolumeAdd = try c.decodeIfPresent(Double.self, forKey: .appVolumeAdd) ?? 1.0
            micVolumeAdd = try c.decodeIfPresent(Double.self, forKey: .micVolumeAdd) ?? 1.0
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(type, forKey: .type)
            try c.encode(rtmpURL, forKey: .rtmpURL)
            try c.encode(rtmpKey, forKey: .rtmpKey)
            try c.encode(BitRate, forKey: .BitRate)
            try c.encode(ChangeBit, forKey: .ChangeBit)
            try c.encode(isLowLatencyRateControlEnabled, forKey: .isLowLatencyRateControlEnabled)
            try c.encode(allowFrameReordering, forKey:.allowFrameReordering)
            try c.encode(h264useCAVLC,forKey: .h264useCAVLC)
            try c.encodeIfPresent(vtSpeedPriority, forKey: .vtSpeedPriority)
            try c.encodeIfPresent(useEnhancedRTMP, forKey: .useEnhancedRTMP)
            try c.encodeIfPresent(isOringinAudio, forKey: .isOringinAudio)
            try c.encode(h264level, forKey: .h264level)
            try c.encodeIfPresent(videoCodec, forKey: .videoCodec)
            try c.encodeIfPresent(hevcLevel, forKey: .hevcLevel)
            try c.encode(BitRateMode, forKey: .BitRateMode)
            try c.encode(videoBuffer, forKey: .videoBuffer)
            try c.encode(useBic, forKey: .useBic)
            try c.encode(dstW, forKey: .dstW)
            try c.encode(dstH, forKey: .dstH)
            try c.encode(odstW, forKey: .odstW)
            try c.encode(odstH, forKey: .odstH)
            try c.encode(streamFramePolicy, forKey: .streamFramePolicy)
            try c.encode(streamAudioSampleRate, forKey: .streamAudioSampleRate)
            try c.encode(streamAudioChannels, forKey: .streamAudioChannels)
            try c.encode(replayKitVideoBufferMB, forKey: .replayKitVideoBufferMB)
            try c.encode(replayKitVideoBufferDurationMS, forKey: .replayKitVideoBufferDurationMS)
            try c.encode(Rotate, forKey: .Rotate)
            try c.encode(RotateOriginal, forKey: .RotateOriginal)
            try c.encode(enableEchoFix, forKey: .enableEchoFix)
            try c.encode(enableNoiseFix, forKey: .enableNoiseFix)
            try c.encode(enableAGCFix, forKey: .enableAGCFix)
            try c.encode(enableMetalAudio, forKey: .enableMetalAudio)
            try c.encodeIfPresent(KeyFrameInterval, forKey: .KeyFrameInterval)
            try c.encodeIfPresent(enableRTMPLog, forKey: .enableRTMPLog)
            try c.encode(appVolume, forKey: .appVolume)
            try c.encode(micVolume, forKey: .micVolume)
            try c.encode(appVolumeAdd, forKey: .appVolumeAdd)
            try c.encode(micVolumeAdd, forKey: .micVolumeAdd)
        }
    }

    struct LogConfig: Codable {
        let type: String
        let logMode: Int
        let logURL: String
        let onlogPage: Bool
        let onAudioPage: Bool
        let enableLog: Bool
        let enableSocketLog:Bool
        let enableTimeDebug:Bool
        let enablePipelineLog:Bool
        let enableRotatelog:Bool
    }

    struct LogMessage: Codable {
        let message: String
    }

    struct OverlayConfigPayload: Codable {
        let type: String
        let config: OverlaySceneConfig?
    }


    private func applyRTMP(_ c: RTMPConfig) {

        sendlog(message:"[Get]RTMP:\(c.rtmpURL):\(fixlogSafeKey(c.rtmpKey)) 使用輕量化編碼:\(c.h264useCAVLC)")

        sendlog(message:"[Get]Bit:\(c.BitRate):\(c.ChangeBit) 允許BFrame:\(c.allowFrameReordering) 低延遲模式:\(c.isLowLatencyRateControlEnabled) E-RTMP:\(c.useEnhancedRTMP ?? false) useBic:\(c.useBic)")

        let codecName = c.videoCodec ?? "H264"
        let hevc = c.hevcLevel ?? "Main"
        
        sendlog(message:"[Get]\(codecName):\(codecName == "HEVC" ? hevc : c.h264level) : \(c.dstW)x\(c.dstH) \(c.videoBuffer) 方向:\(c.Rotate) KF:\(c.KeyFrameInterval ?? -1)")

        sendlog(message:"[Get]OutDraw:\(c.odstW)x\(c.odstH) RotateOriginal:\(c.RotateOriginal) framePolicy:\(c.streamFramePolicy) audioRate:\(c.streamAudioSampleRate) audioChannels:\(c.streamAudioChannels) replayBuffer:\(c.replayKitVideoBufferMB)MB/\(c.replayKitVideoBufferDurationMS)ms")

        RPConfig.shared.updateState(
            RTMPURL: c.rtmpURL,
            RTMPKey: c.rtmpKey,
            h264level: c.h264level,
            videoCodec: c.videoCodec,
            hevcLevel: c.hevcLevel,
            BitRateMode: min(c.BitRateMode, 2),
            BufferCount: c.videoBuffer,
            BitRate: c.BitRate,
            ChangeBit: c.ChangeBit,
            isLowLatencyRateControlEnabled: c.isLowLatencyRateControlEnabled,
            allowFrameReordering: c.allowFrameReordering,
            h264useCAVLC: c.h264useCAVLC,
            vtSpeedPriority: c.vtSpeedPriority ?? c.h264useCAVLC,
            useEnhancedRTMP: c.useEnhancedRTMP,
            useBic: c.useBic,
            Rotate: c.Rotate,
            RotateOriginal: c.RotateOriginal,
            ADWidth: c.dstW,
            ADHeight: c.dstH,
            ODWidth: c.odstW,
            ODHeight: c.odstH,
            streamFramePolicy: c.streamFramePolicy,
            audioSampleRate: StreamAudioSampleRate(rawValue: c.streamAudioSampleRate)?.sampleRate
                ?? StreamAudioSampleRate.defaultRate,
            audioChannels: StreamAudioChannels(rawValue: c.streamAudioChannels)?.channels
                ?? StreamAudioChannels.defaultChannels,
            replayKitVideoBufferMB: c.replayKitVideoBufferMB,
            replayKitVideoBufferDurationMS: c.replayKitVideoBufferDurationMS,
            KeyFrameInterval: c.KeyFrameInterval,
            enableRTMPLog: c.enableRTMPLog
        )

        RPConfig.shared.updateAudio(
            isOringinAudio: c.isOringinAudio,
            AppVolume: c.appVolume,
            MicVolume: c.micVolume,
            AppVolumeAdd: c.appVolumeAdd,
            MicVolumeAdd: c.micVolumeAdd,
            enableNoiseFix: c.enableNoiseFix,
            enableEchoFix: c.enableEchoFix,
            enableAGCFix: c.enableAGCFix,
            enableMetalAudio: c.enableMetalAudio
        )

        onAudioConfigChanged?(
            Float(c.micVolumeAdd),
            c.enableEchoFix,
            c.enableNoiseFix,
            c.enableAGCFix,
            c.enableMetalAudio
        )

        sendlog(message:"[Get]RTMPLog:\(c.enableRTMPLog ?? false)")
        sendlog(message:"[Get]Audio App:\(c.appVolume) Mic:\(c.micVolume) AppAdd:\(c.appVolumeAdd) MicAdd:\(c.micVolumeAdd)")
        sendlog(message:"[Get]Audio 降噪處理:\(c.enableNoiseFix) 回音處理:\(c.enableEchoFix) 自動增益:\(c.enableAGCFix) Metal:\(c.enableMetalAudio) ")

        if !self.isProcessingBatch {
            guard let cont = self.rtmpContinuation else {
                self.logTo("[RTMP] no pending continuation, ignore")
                return
            }
            self.rtmpContinuation = nil
            cont.resume(returning: true)
        }
    }

    private var receiveBuffer = Data()
    private var receiveOffset = 0

    private static let maxBufferSize = 1_048_576

    enum JSONValue: Codable {
        case string(String)
        case int(Int)
        case double(Double)
        case bool(Bool)
        case object([String: JSONValue])
        case array([JSONValue])
        case null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let v = try? container.decode(Bool.self) { self = .bool(v); return }
            if let v = try? container.decode(Int.self) { self = .int(v); return }
            if let v = try? container.decode(Double.self) { self = .double(v); return }
            if let v = try? container.decode(String.self) { self = .string(v); return }
            if let v = try? container.decode([String: JSONValue].self) { self = .object(v); return }
            if let v = try? container.decode([JSONValue].self) { self = .array(v); return }

            self = .null
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .string(let v): try container.encode(v)
            case .int(let v): try container.encode(v)
            case .double(let v): try container.encode(v)
            case .bool(let v): try container.encode(v)
            case .object(let v): try container.encode(v)
            case .array(let v): try container.encode(v)
            case .null: try container.encodeNil()


            }
        }
    }

    

    private func handleJSONPacket(_ data: Data) {
        if RPConfig.shared.enableSocketLog {
            logger.debug("Receive JSON packet \(data.count, privacy: .public) bytes")
        }
        guard JSONDepth.isSafe(data, limit: JSONDepth.maxSocketDepth) else {
            let depth = JSONDepth.maxDepth(data).map { String($0) } ?? "invalid"
            logTo("[Socket] rejected deep/invalid JSON depth=\(depth) bytes=\(data.count)")
            cleanupConnection()
            return
        }

        do {
            let json = try JSONSerialization.jsonObject(with: data)

            if let array = json as? [[String: Any]] {
                for item in array {
                    if let itemData = try? JSONSerialization.data(withJSONObject: item, options: []) {
                        handleSingleJSON(itemData)
                    }
                }
            } else if json is [String: Any] {
                handleSingleJSON(data)
            } else {
                logTo("[Socket] Unknown JSON format")
            }
        } catch {
            logTo("[Socket] JSON decode failed: \(error)")
        }
    }

    private static let parsingQueue = DispatchQueue(
        label: "SocketClientParsingQueue",
        qos: .userInitiated,
        attributes: .concurrent
    )

    let decoder = JSONDecoder()

    private func handleSingleJSON(_ data: Data) {
        SocketClient.parsingQueue.async { [weak self] in
            guard let self = self else { return }

            let base: TypePayload
            do {
                base = try decoder.decode(TypePayload.self, from: data)
            } catch {
                self.logTo("[Socket]Decode failed ❌ \(error)")
                return
            }

            self.queue.async { [data] in
                self.handleSingleJSONOnQueue(data: data, type: base.type)
            }
        }
    }


    private func handleSingleJSONOnQueue(data: Data, type: String) {
        self.isProcessingRemoteUpdate = true
        defer { self.isProcessingRemoteUpdate = false }

            
            

            switch type {

            case "testRTMP":
                Task { @MainActor in
                    let rtmp = await self.requestRTMPKEY()
                    let log  = await self.requestLogConfig()
                    self.logTo("RTMP: \(rtmp) LogConfig: \(log)")
                }

            case "BatchEnded":
                self.logTo("Batch Get All Req RTMP:\(self.didReceiveRTMPInBatch) Log:\(self.didReceiveLogConfigInBatch) Overlay:\(self.didReceiveOverlayConfigInBatch)")
                guard let cont = self.rtmpBatchContinuation else {
                    self.logTo("[rtmpBatch] no pending continuation, ignore")
                    return
                }
                let success = self.didReceiveRTMPInBatch && self.didReceiveOverlayConfigInBatch
                self.rtmpBatchContinuation = nil
                self.isProcessingBatch = false
                updateLogFixState()
                updateONLogFixState()
                if !success {
                    self.logTo("[rtmpBatch] required config missing or decode failed")
                    self._closeConnection()
                }
                cont.resume(returning: success)

            case "UPSet":
                logger.debug("DATA:\(data, privacy: .public)")
                logTo("UPSet結果得到了！\n\(data)")
                if let resultValue = try? decoder.decode([String: JSONValue].self, from: data),
                   let key = resultValue["key"]?.rawValue as? String,
                   let rawValue = resultValue["value"]?.rawValue {
                   let safeValue: Any? = {
                         if rawValue is NSNull { return nil }
                         return rawValue
                   }()

                    logTo("UPGet -> \(String(describing:key)) \(String(describing: safeValue))")


                    Task {
                        if let cont = await self.continuationStore.take(for: key) {
                            cont.resume(returning: safeValue)
                        }
                    }
                }

            case "logConfig":
                if let env = try? decoder.decode(LogConfig.self, from: data) {
                    RPConfig.shared.logMode = env.logMode
                    RPConfig.shared.logURL = env.logURL
                    RPConfig.shared.onLogPage = env.onlogPage
                    RPConfig.shared.onAudioPage = env.onAudioPage
                    RPConfig.shared.enableLog = env.enableLog
                    RPConfig.shared.enableSocketLog = env.enableSocketLog
                    if RPConfig.isSideload {
                        RPConfig.shared.enableSocketLog = true
                    }
                    RPConfig.shared.enableTimeDebug = env.enableTimeDebug
                    RPConfig.shared.enablePipelineLog = env.enablePipelineLog
                    
                    RPConfig.shared.enableRotateLog = env.enableRotatelog

                    RPConfig.shared.applyLogMode()
                    self.didReceiveLogConfigInBatch = true

                    SocketClient.shared.sendLogBatch(entries: [
                        "[Get]logMode:\(env.logMode) logURL:\(env.logURL) SocketLog:\(RPConfig.shared.enableSocketLog) TimeDebug:\(env.enableTimeDebug)",
                        "[Get]onLog:\(env.onlogPage) onAudio:\(env.onAudioPage) EnableLog:\(env.enableLog) RotateDebug:\(env.enableRotatelog)"

                    ])

                    if !self.isProcessingBatch {
                        guard let cont = self.logContinuation else {
                            SocketClient.shared.sendLog(message: "[LogConfig] no pending continuation, ignore")
                            return
                        }
                        self.logContinuation = nil
                        cont.resume(returning: true)
                    }
                } else {
                    SocketClient.shared.sendLog(message:"[Socket] logConfig decode failed")
                    if !self.isProcessingBatch {
                        guard let cont = self.logContinuation else {
                            SocketClient.shared.sendLog(message:"[LogConfig] no pending continuation, ignore")
                            return
                        }
                        self.logContinuation = nil
                        cont.resume(returning: false)
                    }
                }

            case "RTMP":
                do {
                    let env = try decoder.decode(RTMPConfig.self, from: data)
                    logTo("[RTMP] Fetched url=\(env.rtmpURL) key=\(fixlogSafeKey(env.rtmpKey))")
                    applyRTMP(env)
                    self.didReceiveRTMPInBatch = true
                } catch {
                    let raw = String(data: data, encoding: .utf8) ?? "?"
                    logTo("[Socket] RTMP decode error: \(error) data=\(raw.prefix(200))")
                    if !self.isProcessingBatch {
                        guard let cont = self.rtmpContinuation else {
                            self.logTo("[RTMP] no pending continuation, ignore")
                            return
                        }
                        self.rtmpContinuation = nil
                        cont.resume(returning: true)
                    }
                }

            case "overlayConfig":
                do {
                    let payload = try decoder.decode(OverlayConfigPayload.self, from: data)
                    if let config = payload.config {
                        OutputOverlayMetalRenderer.shared.apply(config: config)
                        self.didReceiveOverlayConfigInBatch = true
                    } else {
                        OutputOverlayMetalRenderer.shared.reloadConfig()
                        self.logTo("[Socket] overlayConfig missing config, fallback reload from App Group")
                    }
                } catch {
                    let raw = String(data: data, encoding: .utf8) ?? "?"
                    self.logTo("[Socket] overlayConfig decode error: \(error) data=\(raw.prefix(200))")
                    OutputOverlayMetalRenderer.shared.reloadConfig()
                }

            case "log":
                if let env = try? decoder.decode(LogMessage.self, from: data) {
                    self.logTo("[Extension] Get \(env.message)")
                } else {
                    logTo("[Socket] log decode failed")
                }

            case "keepalive":
                sendPayload(["type": "heartbeat"])

            case "pushState":
                if let dict = try? decoder.decode([String: JSONValue].self, from: data),
                   let key = dict["key"]?.rawValue as? String,
                   let rawValue = dict["value"]?.rawValue {
                    logTo("[PushState] \(key) = \(rawValue)")
                    if key == "onAudioPage", let boolVal = rawValue as? Bool {
                        RPConfig.shared.onAudioPage = boolVal
                    }
                    onPageStateChanged?(key, rawValue)
                }

            default:
                logTo("[Socket] Unknown type: \(type)")
            }

        
    }
    

    private func processReceiveBuffer() {
        while true {
            let searchRange = receiveBuffer[receiveOffset...]
            guard let newlineIndex = searchRange.firstIndex(of: 0x0A) else {
                break
            }

            let lineData = receiveBuffer[receiveOffset..<newlineIndex]
            receiveOffset = newlineIndex + 1

            guard !lineData.isEmpty else { continue }

            handleJSONPacket(Data(lineData))
        }

        if receiveOffset > receiveBuffer.count / 2 {
            receiveBuffer.removeSubrange(0..<receiveOffset)
            receiveOffset = 0
        }

    }

    // MARK: - 接收資料
    // 以遞迴 callback 取代 Task + withCheckedThrowingContinuation。
    // connection 以 start(queue:) 起動，receive callback 保證在 queue 上觸發，
    // 所有狀態存取因此被同一條序列 queue 序列化，無跨執行緒 race。
    // 連線被 _closeConnection/cleanupConnection 置空或取消時，
    // callback 的 `connection === currentConnection` 檢查即失效，不會再 re-arm。
    // 注意：re-arm 必須經由 queue.async，避免 NWConnection 在資料已緩衝時
    // 同步觸發 completion handler 造成 unbounded recursion（見 Docs/nw-recursion.md）。
    private func startReceiveLoop() {
        guard let con = self.connection else { return }
        let currentConnection = con

        con.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard self.connection === currentConnection else { return }

            if let data = data {
                if RPConfig.shared.enableSocketLog {
                    logger.debug("Socket received \(data.count, privacy: .public) bytes")
                }

                self.receiveBuffer.append(data)

                if self.receiveBuffer.count > SocketClient.maxBufferSize {
                    if let newlineIndex = self.receiveBuffer[receiveOffset...].firstIndex(of: 0x0A) {
                        self.receiveBuffer.removeSubrange(0..<(newlineIndex + 1))
                        self.receiveOffset = 0
                        self.logTo("Buffer exceeded \(SocketClient.maxBufferSize) bytes, dropped oversized line and resynced")
                    } else {
                        self.logTo("Buffer exceeded \(SocketClient.maxBufferSize) bytes with no newline, closing connection")
                        self.cleanupConnection()
                        return
                    }
                }

                self.processReceiveBuffer()
            }

            guard self.connection === currentConnection else { return }

            if isComplete {
                if self.receiveOffset < self.receiveBuffer.count {
                    self.processReceiveBuffer()
                }
                self.cleanupConnection()
                return
            }

            if let error = error {
                self.logTo("Socket receive error: \(error), closing connection")

                // 接收失敗只提供恢復提示；不要求主 App 拆除其他健康連線，也不保證喚醒 App。
                CFNotificationCenterPostNotification(
                    CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName("liveAPP.SocketRestart" as CFString),
                    nil,
                    nil,
                    true
                )

                self.cleanupConnection()
                return
            }

            self.queue.async { [weak self] in
                self?.startReceiveLoop()
            }
        }
    }

    // private var localChangesObserver: NSObjectProtocol?

    // MARK: - 監聽本地 UserDefaults 因為目前沒有需要主動推送的設定變更，但未來如果有需要，可以考慮加入這個功能
    // private func observeLocalChanges() {
    //     localChangesObserver = NotificationCenter.default.addObserver(
    //         forName: UserDefaults.didChangeNotification,
    //         object: nil,
    //         queue: .main
    //     ) { [weak self] _ in
    //         guard let self = self, !self.isProcessingRemoteUpdate else { return }
    //         let defaults = UserDefaults.standard
    //         for (key, value) in defaults.dictionaryRepresentation() {
    //             self.sendSettings(key: key, value: value)
    //         }
    //     }

    // }

    // private func stopObservingLocalChanges() {
    //     if let observer = localChangesObserver {
    //         NotificationCenter.default.removeObserver(observer)
    //         localChangesObserver = nil
    //     }
    // }

    // MARK: - 初次同步
    // private func sendInitialUserDefaults() {
    //     let defaults = UserDefaults.standard
    //     for (key, value) in defaults.dictionaryRepresentation() {
    //         sendSettings(key: key, value: value)
    //     }
    // }

    // MARK: - JSON 安全轉換
    private func safeJSONValue(_ value: Any) -> Any {
        switch value {
        case let date as Date:
            return ISO8601DateFormatter().string(from: date)
        case let url as URL:
            return url.absoluteString
        case let data as Data:
            return data.base64EncodedString()
        case let dict as [String: Any]:
            return dict.mapValues { safeJSONValue($0) }
        case let array as [Any]:
            return array.map { safeJSONValue($0) }
        default:
            return value
        }
    }
}

