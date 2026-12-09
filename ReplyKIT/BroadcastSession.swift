import Foundation
import HaishinKit
import RTMPHaishinKit

/// RTMP 連線與推流物件；影片／音訊設定仍由 SampleHandler 的 pipeline 負責。
protocol BroadcastSessionHost: AnyObject, Sendable {
    var mediaMixer: MediaMixer { get }
    var DWidth: Int { get }
    var DHeight: Int { get }
    func applyAllVideoSettings(width: Int, height: Int, stream: RTMPStream?, setSize: Bool) async -> Bool
    func stopBroadcastWithError(_ message: String)
    func setSessionReady(_ ready: Bool)
}

final class BroadcastSession: @unchecked Sendable {
    enum ReconnectStatus: String {
        case attempting
        case success
        case failed
        case exhausted
    }

    private weak var host: BroadcastSessionHost?
    private(set) var connection: RTMPConnection?
    private(set) var rtmpStream: RTMPStream!
    private var reconnectAttempt = 0
    private var isReconnecting = false

    init(host: BroadcastSessionHost) {
        self.host = host
    }

    /// 建立 RTMPConnection／RTMPStream；log callback 由 SampleHandler 安裝。
    func configure(enhanced: Bool) {
        connection = RTMPConnection(
            useEnhancedRTMP: enhanced,
            minimumLogLevel: RPConfig.shared.state.enableRTMPLog ? .debug : .warn
        )
        if let connection {
            rtmpStream = RTMPStream(connection: connection)
        }
    }

    func resetReconnectState() {
        reconnectAttempt = 0
        isReconnecting = false
    }

    func start(url:String?,key:String?) async {
        guard let host else { return }

        // 設定重連回呼（取代 attemptReconnect）
        await connection?.setReconnectEnabled(true)
        await connection?.setOnReconnectStateChanged { [weak self] state in
            guard let self, let host = self.host else { return }
            switch state {
            case .started(let attempt, let maxAttempts):
                sendlog(message: "🔄 RTMP 正在重連 (第 \(attempt)/\(maxAttempts) 次)...")
                reconnectAttempt = attempt
                if attempt > 0 {
                    notifyReconnectStatus(.attempting, attempt: attempt)
                    isReconnecting = true
                }
            case .succeeded:
                sendlog(message: "🎉 RTMP 重連成功")
                reconnectAttempt = 0
                isReconnecting = false
                host.setSessionReady(true)
                notifyReconnectStatus(.success)
                await host.mediaMixer.startRunning()
            case .failed(let error):
                sendlog(message: "RTMP 重連失敗 \(error)")
                if reconnectAttempt > 0 {
                    notifyReconnectStatus(.failed, attempt: reconnectAttempt)
                }
            case .exhausted:
                sendlog(message: "⚠️ RTMP 重連次數已達上限，停止直播")
                reconnectAttempt = 0
                isReconnecting = false
                notifyReconnectStatus(.exhausted)
                host.stopBroadcastWithError("RTMP 重連次數已達上限")
            }
        }

        do {

            guard let url = url ,let key = key else {
                host.stopBroadcastWithError("RTMP配置取得異常!")
                return
            }

            sendlog(message: "🔄 RTMP connect \(url)")
            let connectResult = try await connection?.connect(url)
            sendlog(message: "🔄 RTMP connect 完成: \(connectResult?.description ?? "nil")")


            sendlog(message:"🎉 RTMP:\(url)/ KEY:\(fixlogSafeKey(key)) 連線成功",flush: true)

            if let conn = connection {
                let supported = await rtmpStream.ensureVideoCodecSupported(by: conn)
                if !supported {
                    RPConfig.shared.state.videoCodec = "H264"
                    sendlog(message: "⚠️ HEVC 不被 server 支援，自動降級為 H.264")
                    await host.applyAllVideoSettings(width: host.DWidth, height: host.DHeight, stream: nil, setSize: false)
                }
            }

            // step 4: 推流並標記 session ready（await publish，不吞錯誤、不佔用 MainActor）
            sendlog(message: "🔄 RTMP publish \(fixlogSafeKey(key))")

            do {
                _ = try await rtmpStream.publish(key)

                await MainActor.run { host.setSessionReady(true) }

                sendlog(message: "🎉 RTMP 推流成功", flush: true)
                logger.info("🎉 RTMP 推流成功")

                reconnectAttempt = 0
                isReconnecting = false
                notifyReconnectStatus(.success)
            } catch {
                sendlog(message: "❌ RTMP publish 失敗 \(error)，由 RTMPConnection 自動重連")
            }

        }  catch RTMPConnection.Error.requestFailed(let response) {
            sendlog(message: "RTMP 服務器連線失敗 \(response)，由 RTMPConnection 自動重連")

    }  catch RTMPStream.Error.requestFailed(let response) {
            sendlog(message: "RTMP 推流失敗 \(response)，由 RTMPConnection 自動重連")


        } catch {
            sendlog(message: "RTMP 其他錯誤 \(error)，由 RTMPConnection 自動重連")

    }


    }

    /// 關閉順序與原本 SampleHandler 一致：stream → mixer → connection。
    func close() async {
        if let stream = rtmpStream {
            _ = try? await stream.close()
            await host?.mediaMixer.removeOutput(stream)
        }

        await host?.mediaMixer.stopRunning()
        _ = try? await connection?.close()

        rtmpStream = nil
        connection = nil
    }

    private func notifyReconnectStatus(_ status: ReconnectStatus, attempt: Int = 0) {
        let payload: [String: Any] = [
            "type": "reconnectStatus",
            "status": status.rawValue,
            "attempt": attempt
        ]
        SocketClient.shared.sendPayload(payload)
    }
}
