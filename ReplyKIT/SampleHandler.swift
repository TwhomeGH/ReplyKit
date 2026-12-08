//
//  SampleHandler.swift
//  ReplyKIT
//
//  Created by user on 2025/8/24.
//

import MediaPlayer
import VideoToolbox
import ReplayKit
import RTMPHaishinKit

import os

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

import HaishinKit
import AVFoundation    // 提供 AVAudioPCMBuffer, AVAudioFormat, AVAudioTime 等
import CoreAudio
import CoreMedia       // 提供 CMSampleBuffer, CMSampleBufferGetFormatDescription 等
import CoreImage
import MachO


import os
import Foundation


let logger = Logger(subsystem: "nuclear.liveAPP.ReplyKit", category: "extension")

class SharedDefaults {
    static let group:UserDefaults? = UserDefaults(
        suiteName: "group.nuclear.liveAPP"
    ) ?? .standard
}


@available(iOS 10.0, *)
class SampleHandler: RPBroadcastSampleHandler , @unchecked Sendable{




    var DWidth = 0
    var DHeight = 0


    var rtmpURL:String?
    var rtmpKey:String?


    var audioProcessor: AudioProcessor?
    var videoProcessor: VideoFrameProcessor?

    var streamStataus:MyStreamBitRateStrategy?

    var volumeCheckTimer: Timer?
    private var lastRuntimeDebugConfigVersion = 0
    /// 避免重複註冊／移除；deinit 與 broadcastEnd 都可能呼叫移除。
    private var observersRegistered = false
    private var registeredEvents: [String] = []

    var volumeNotifier : VolumeNotifier?






#if os(iOS)
    private var currentOrientation: UIDeviceOrientation = .portrait
    private var nowOrientation: UIDeviceOrientation = .landscapeLeft

#else
    private var currentOrientation: Int = 0
    private var nowOrientation:Int = 0

#endif


    // MARK: 用戶設置輸出寬高
    var ADWidth : Int = 0
    var ADHeight : Int = 0

    // MARK: 給畫布實際輸出寬高
    var ODWidth : Int = 0
    var ODHeight : Int = 0



    private var lastVideoOrientation: AVCaptureVideoOrientation?








    // MARK: 全局 MediaMixer
    private let capturePipeline = CaptureMediaPipeline()
    private var captureLease: CaptureLease?
    var mediaMixer: MediaMixer { capturePipeline.mixer }



    private var lastTimestamp: CMTime = .zero



    private var needVideoConfiguration = false
    private var needsReplayKitDimensionReport = false
    private let videoConfigurationGate = ReplayVideoConfigurationGate()
    private var needAudioConfiguration = false

    private var isSessionReady = false
    private var appVolume: Float = 1.0
    private var micVolume: Float = 1.0
    private var appAddVolume: Float = 1.0
    private var micAddVolume: Float = 1.0

    // MARK: 推流物件 RTMP
    private var streamDiagnosticsProbe: StreamDiagnosticsProbe?
    private var streamDiagnosticsTask: Task<Void, Never>?
    private let videoHealth = VideoHealthMonitor()
    private let audioHealth = AudioHealthMonitor()
    private let audioFormatLogger = AudioFormatLogger()
    private var rtmpConnection :RTMPConnection?
    private var rtmpStream : RTMPStream!


    private var lastConfiguredSize: CGSize? = nil

    // MARK: 重連狀態（由 RTMPConnection 內建處理，此處僅保留回呼通知）
    private var isInitialSyncDone = false

    // AdaptiveVideoBufferManager 已停用（2025.06）
    // setVideoInputBufferCounts 僅為 stored property setter，HaishinKit 的 buffering policy
    // 在 stream 啟動時就已固定，runtime 呼叫無效。初始化時設定一次即可。
    // private var adaptiveBufferManager: AdaptiveVideoBufferManager?

    /// 串行讀取並一次套用兩軌設定；通知只標記需重新同步。
    private let volumeSyncLock = NSLock()
    private var storedVolumeSync: ReplayVolumeSynchronizer?
    private var volumeSync: ReplayVolumeSynchronizer {
        volumeSyncLock.lock()
        defer { volumeSyncLock.unlock() }
        if let storedVolumeSync { return storedVolumeSync }
        let sync = ReplayVolumeSynchronizer(mixer: mediaMixer) { [weak self] app, mic, gain in
            await self?.audioProcessor?.setControlVolumes(app: app, mic: mic, micGain: gain)
        }
        storedVolumeSync = sync
        return sync
    }

    // MARK: 註冊所有事件
    func registerObservers() {
        guard !observersRegistered else { return }
        let events = Eventlisten.shared.eventNames
        guard !events.isEmpty else { return }
        observersRegistered = true
        registeredEvents = events
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for event in events {
            CFNotificationCenterAddObserver(center,
                                            UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque()),
                                            { (_, observer, name, _, _) in
                guard let observer = observer,
                      let cfName = name else { return }
                let handler = Unmanaged<SampleHandler>.fromOpaque(observer).takeUnretainedValue()
                let eventName = cfName.rawValue as String
                handler.handleEvent(eventName: eventName)
            },
                                            event as CFString,
                                            nil,
                                            .deliverImmediately)
        }
        logger.debug("ReplyKit observers registered count=\(events.count)")
    }


    // MARK: 移除所有觀察者
    private func removeObservers() {
        guard observersRegistered else { return }
        observersRegistered = false
        let events = registeredEvents
        registeredEvents.removeAll()
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for event in events {
            CFNotificationCenterRemoveObserver(center,
                                               UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque()),
                                               CFNotificationName(event as CFString),
                                               nil)
        }
        logger.debug("ReplyKit observers removed count=\(events.count)")
    }

    private func reloadVideoDimensions(trigger: String) async -> (
        adWidth: Int,
        adHeight: Int,
        outWidth: Int,
        outHeight: Int
    )? {
        if !RPConfig.shared.enableSocketLog {
            RPConfig.shared.updateState(
                ADWidth: SharedDefaults.group?.integer(forKey: "dstW") ?? 0,
                ADHeight: SharedDefaults.group?.integer(forKey: "dstH") ?? 0,
                ODWidth: SharedDefaults.group?.integer(forKey: "odstW") ?? 0,
                ODHeight: SharedDefaults.group?.integer(forKey: "odstH") ?? 0
            )
        }

        let state = RPConfig.shared.state
        let adWidth = state.ADWidth
        let adHeight = state.ADHeight
        let outWidth = state.ODWidth
        let outHeight = state.ODHeight

        if RPConfig.shared.enableSocketLog,
           adWidth <= 0,
           adHeight <= 0,
           outWidth <= 0,
           outHeight <= 0 {
            sendlog(message: "\(trigger) 跳過: socket 初始 RTMP batch 尚未同步尺寸")
            return nil
        }

        ADWidth = adWidth
        ADHeight = adHeight
        ODWidth = outWidth
        ODHeight = outHeight

        return (adWidth, adHeight, outWidth, outHeight)
    }

    private func applyVideoDimensions(trigger: String) async {
        guard let dims = await reloadVideoDimensions(trigger: trigger) else {
            sendlog(message: "\(trigger) 跳過: socket 尺寸未完整回傳")
            return
        }

        let encoderWidth: Int
        let encoderHeight: Int
        if dims.outWidth > 0 && dims.outHeight > 0 {
            encoderWidth = dims.outWidth
            encoderHeight = dims.outHeight
        } else if dims.adWidth > 0 && dims.adHeight > 0 {
            encoderWidth = dims.adWidth
            encoderHeight = dims.adHeight
        } else {
            sendlog(message: "\(trigger) 跳過: AD=\(dims.adWidth)x\(dims.adHeight) OD=\(dims.outWidth)x\(dims.outHeight) 無有效尺寸")
            return
        }

        videoProcessor?.updateRotatorDimensions(
            adWidth: dims.adWidth,
            adHeight: dims.adHeight,
            outWidth: dims.outWidth,
            outHeight: dims.outHeight
        )

        await applyAllVideoSettings(width: encoderWidth, height: encoderHeight)
        sendlog(message: "\(trigger): encoder=\(encoderWidth)x\(encoderHeight) AD=\(dims.adWidth)x\(dims.adHeight) OD=\(dims.outWidth)x\(dims.outHeight)")
    }

    actor FrameState {
        var frameRate: Double = 30.0

        init(frameRate:Double = 30.0){
            self.frameRate = frameRate
        }
        func set(frame:Double){
            self.frameRate = frame
        }
        func get() -> Double {
            return self.frameRate
        }
    }

    /// App Group 是正常安裝的單一來源；只有沒有 App Group（側載）才向
    /// Socket 要單一 key，避免每個 debug toggle 都多一次網路 round-trip。
    private func resolveBool(_ key: String, fallback: Bool) async -> Bool {
        if let defaults = SharedDefaults.group,
           defaults.object(forKey: key) != nil {
            return defaults.bool(forKey: key)
        }
        if let raw = try? await SocketClient.shared.requestSet(for: key, type: "Bool"),
           let value = raw as? Bool {
            return value
        }
        return fallback
    }

    private func resolveInt(_ key: String, fallback: Int) async -> Int {
        if let defaults = SharedDefaults.group,
           defaults.object(forKey: key) != nil {
            return defaults.integer(forKey: key)
        }
        if let raw = try? await SocketClient.shared.requestSet(for: key, type: "Int"),
           let value = raw as? Int {
            return value
        }
        return fallback
    }

    /// 套用單一版本化快照；舊的逐 key 事件仍保留給側載與外部相容呼叫。
    private func applyRuntimeDebugConfig(_ config: RuntimeDebugConfig) async {
        guard config.version >= lastRuntimeDebugConfigVersion else { return }
        lastRuntimeDebugConfigVersion = config.version
        videoProcessor?.setRotatorDebug(config.rotateDebug)
        videoProcessor?.setRotatorTsDebug(config.timeDebug)
        RPConfig.shared.enablePipelineLog = config.pipelineLog
        RPConfig.shared.enableSocketLog = config.socketLog
        sendlog(message: "[DebugConfig] v\(config.version) rotate=\(config.rotateDebug) time=\(config.timeDebug) pipeline=\(config.pipelineLog) socket=\(config.socketLog) geometry=\(config.rotation)/\(config.rotateOriginal)")

        let state = RPConfig.shared.state
        guard config.includesGeometry,
              config.rotation != state.Rotate || config.rotateOriginal != state.RotateOriginal else {
            return
        }
        RPConfig.shared.updateState(
            Rotate: config.rotation, RotateOriginal: config.rotateOriginal)
        guard rtmpStream != nil else {
            sendlog(message: "[DebugConfig] geometry deferred until stream starts")
            return
        }
        let geometry = resolvedStreamGeometry()
        var settings = await rtmpStream.videoSettings
        settings.videoSize = geometry.encoderSize
        await mediaMixer.setVideoOrientation(
            geometry.orientation == .portrait ? .portrait : .landscapeRight)
        sendlog(message: "[DebugConfig] geometry encoder=\(Int(geometry.encoderSize.width))x\(Int(geometry.encoderSize.height)) capture=\(Int(geometry.captureBufferSize.width))x\(Int(geometry.captureBufferSize.height))")
        try? await rtmpStream.setVideoSettings(settings)
        await rtmpStream.restartVideoEncoding(reason: "runtime rotation config updated")
    }

    // MARK: 統一處理事件
    func handleEvent(eventName: String) {
        switch eventName {

        case "micVolumeChanged", "appVolumeChanged", "micAdd", "appAdd":
            Task { await volumeSync.requestRefresh() }

        case RuntimeDebugConfig.notificationName:
            Task {
                guard let config = RuntimeDebugConfig.load(from: SharedDefaults.group) else { return }
                await applyRuntimeDebugConfig(config)
            }

        case "SocketRetry":
            sendlog(message: "收到 SocketRetry，觸發連線")
            SocketClient.shared.connect()

            break



        case "DebugRotate":
            Task {
                let enabled = await resolveBool("EnableRotatelog", fallback: false)
                videoProcessor?.setRotatorDebug(enabled)
                sendlog(message: "[旋轉日誌變化] VideoRotate \(enabled)")
            }

        case "DebugTime":
            Task {
                let enabled = await resolveBool("EnableTimeDebug", fallback: false)
                videoProcessor?.setRotatorTsDebug(enabled)
                sendlog(message: "[旋轉日誌時間軸檢查] VideoTime \(enabled)")
            }

        case "DebugPipeline":
            Task {
                let enabled = await resolveBool("EnablePipelineLog", fallback: false)
                RPConfig.shared.enablePipelineLog = enabled
                sendlog(message: "[管線調試日誌] enablePipelineLog \(enabled)")
            }



        case "RotateOriginal":
            Task {
                let enabled = await resolveBool("RotateOriginal", fallback: false)
                RPConfig.shared.updateState(RotateOriginal: enabled)
                sendlog(message: "[RotateOriginal 變換] \(enabled)")
            }



        case "VideoReconfig":
            sendlog(message: "[VideoReconfig] 重置視訊設定")
            needVideoConfiguration = true
            break



        case "Rotate":
            Task {
                let rotation = await resolveInt("Rotate", fallback: 90)
                RPConfig.shared.updateState(Rotate: rotation)
                let geometry = resolvedStreamGeometry()
                var videoSettings = await rtmpStream.videoSettings
                videoSettings.videoSize = geometry.encoderSize
                await mediaMixer.setVideoOrientation(
                    geometry.orientation == .portrait ? .portrait : .landscapeRight)

                sendlog(message: "RVideoSET encoder=\(Int(geometry.encoderSize.width))x\(Int(geometry.encoderSize.height)) capture=\(Int(geometry.captureBufferSize.width))x\(Int(geometry.captureBufferSize.height))")
                sendlog(message: "[Rotate變換] \(rotation)")

                try? await rtmpStream.setVideoSettings(videoSettings)
                await rtmpStream.restartVideoEncoding(reason: "video Rotate settings updated")
            }


        case "SocketLog":
            Task {
                let enabled = await resolveBool("EnableSocketlog", fallback: false)
                RPConfig.shared.enableSocketLog = enabled
                sendlog(message: "[Socket日誌開關] \(enabled)")
            }


        case "ChangeBit":

            _ = Task {

                var Rlog=SharedDefaults.group?.bool(forKey: "ChangeBit") ?? false

                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "ChangeBit", type: "Bool") {

                        if let av = raw as? Bool {
                            let oldV = Rlog
                            Rlog = av

                            logger.debug("ChangeBit \(av)")
                            sendlog(message: "Socket原始ChangeBit數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("ChangeBit 型別錯誤: \(type(of: raw))")
                        }

                    }
                }

                sendlog(message:"[網路]碼率控制: \(Rlog)")


            }

            break

        case "bitRateChange":

            _ = Task {

                var newBitRate = SharedDefaults.group?.integer(forKey: "bitRate") ?? 6_000_000

                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "bitRate", type: "Int") {
                        if let av = raw as? Int {
                            let oldV = newBitRate
                            newBitRate = av
                            logger.debug("bitRateChange \(av)")
                            sendlog(message: "Socket原始bitRate數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("bitRateChange 型別錯誤: \(type(of: raw))")
                        }
                    }
                }

                guard newBitRate > 0 else { return }
                RPConfig.shared.state.BitRate = newBitRate

                var settings = await rtmpStream.videoSettings
                settings.bitRate = newBitRate

                try? await rtmpStream.setVideoSettings(settings)

                sendlog(message: "bitRateChange: 更新 bitrate=\(newBitRate/1000)kbps")
            }

            break





        case "logURL":

            _ = Task {

                var logM=SharedDefaults.group?.string(
                    forKey: "logURL"
                ) ?? "http://192.168.0.242/post"

                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "logURL", type: "String") {

                        if let av = raw as? String {
                            let oldV = logM
                            logM = av

                            logger.debug("logURL \(av)")
                            sendlog(message: "Socket原始logURL數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("logURL 型別錯誤: \(type(of: raw))")
                        }

                    }
                }

                RPConfig.shared.logURL = logM
                sendlog(message: "LOG URL: \(logM)")

            }

            break



        case "logMode":

            _ = Task {

                var logM=SharedDefaults.group?.integer(forKey: "logMode") ?? 0
                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "logMode", type: "Int") {

                        if let av = raw as? Int {
                            let oldV = logM
                            logM = av

                            logger.debug("logMode \(av)")
                            sendlog(message: "Socket原始logMode數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("logMode 型別錯誤: \(type(of: raw))")
                        }

                    }
                }

                sendlog(message: "LOG Mode \(logM)")

                RPConfig.shared.logMode=logM
                RPConfig.shared.applyLogMode()

            }

            break




        case "onlogPage":
            updateLogPageState()

            break



        case "VideoSet":
            Task {
                let mediaSet = await mediaMixer.videoInputFormats


                let fps = await mediaMixer.frameRate

                let videoSet = await rtmpStream.videoSettings

                let track = await mediaMixer.videoMixerSettings.mainTrack

                sendlog(message: "FrameRate:\(fps) \nmediaSet:\(mediaSet) \nVTrack:\(track)\nVideoSet:\(videoSet)")



            }

            break

        case "OutW":


            Task {
                await self.applyVideoDimensions(trigger: "OutW")
            }

            break



        case "OutH":


            Task {
                await self.applyVideoDimensions(trigger: "OutH")
            }

            break





        case "Enablelog":

            _ = Task {
                var Enablelog=SharedDefaults.group?.bool(forKey: "Enablelog") ?? false

                if RPConfig.shared.enableSocketLog {
                    if let raw = try await SocketClient.shared.requestSet(for: "Enablelog", type: "Bool") {

                        if let av = raw as? Bool {
                            let oldV = Enablelog
                            Enablelog = av

                            logger.debug("EnableLog \(av)")
                            sendlog(message: "Socket原始EnableLog數據包:\(av) -> \(oldV)")
                        } else {
                            logger.error("EnableLog 型別錯誤: \(type(of: raw))")
                        }

                    }
                }

                sendlog(message: "開關日誌log \(Enablelog)")
                RPConfig.shared.enableLog=Enablelog


            }


            break




        case "onAudioPage":
            let APage: Bool
            if RPConfig.isSideload {
                APage = !RPConfig.shared.onAudioPage
            } else {
                APage = SharedDefaults.group?.bool(forKey: "onAudioPage") ?? false
            }
            RPConfig.shared.onAudioPage = APage

            if audioProcessor != nil && processorsInitialized {
                audioProcessor?.updatePage(status: APage)
            }

            break





        case "PauseStream":
            // TODO: 這裡不應該調用系統用函數
            //self.broadcastPaused()
            sendlog(message: "你暫停直播畫面！")

            break

        case "ResumeStream":
            // TODO: 這裡不應該調用系統用函數
            //self.broadcastResumed()
            sendlog(message: "你恢復了直播畫面！")

            break

        case OverlayConfigStore.notificationName:
            let config = OverlayConfigStore.load()
            OutputOverlayMetalRenderer.shared.reloadConfig()
            sendlog(message: "Overlay 配置更新 enabled=\(config.enabled) time=\(config.time.enabled) anchor=\(config.time.anchor.rawValue)")
            break



        default:
            break
        }
    }



    // MARK: 初始化
    override init() {
        StreamLogReceiver.install()

        ADWidth = RPConfig.shared.state.ADWidth
        ADHeight = RPConfig.shared.state.ADHeight

        ODWidth = RPConfig.shared.state.ODWidth
        ODHeight = RPConfig.shared.state.ODHeight

        super.init()

        registerObservers()
        logger.info("ReplyKit Debug")

    }

    deinit {
        logger.info("ReplyKit Debug deinit")
        removeObservers()

    }







#if os(iOS)
    // --- 將原來的 updateVideoOrientation 改成下面這個 ---
    func avOrientation(from deviceOrientation: UIDeviceOrientation) -> AVCaptureVideoOrientation? {
        switch deviceOrientation {
        case .portrait:
            return .portrait
        case .portraitUpsideDown:
            return .portraitUpsideDown
        case .landscapeLeft:
            // 注意：UIDevice.landscapeLeft 表示裝置左邊朝下，對 camera 方向可能要反向映射視鏡頭而定

            return .landscapeLeft
        case .landscapeRight:
            return .landscapeRight
        default:
            return .landscapeLeft
        }
    }

    func isLandscape(_ orientation: AVCaptureVideoOrientation) -> Bool {
        switch orientation {
        case .landscapeLeft, .landscapeRight:
            return true
        default:
            return false
        }
    }


    // MARK: 更新視訊方向 可能已棄用未使用
    func updateVideoOrientation(from orientation: UIDeviceOrientation) async {
        // 轉成 AVFoundation 的方向

        guard let avOrientation = avOrientation(from: orientation) else { return }

        sendlog(message: "[旋轉時間軸] updateVideoOrientation device:\(orientation.rawValue) av:\(avOrientation.rawValue)")

        var videoSettings = await rtmpStream.videoSettings
        var size = videoSettings.videoSize


        let newSize:CGSize

        if ODWidth > 0 && ODHeight > 0 {
            sendlog(message: "[旋轉時間軸] 畫布設定寬高：\(ODWidth) x \(ODHeight)")
            size.width = CGFloat(ODHeight)
            size.height = CGFloat(ODWidth)
        }else if ADWidth > 0 && ADHeight > 0 {
            sendlog(message: "[旋轉時間軸] 用戶設定目標寬高：\(ADWidth) x \(ADHeight)")
            size.width = CGFloat(ADHeight)
            size.height = CGFloat(ADWidth)
        }

        switch avOrientation {
        case .portrait, .portraitUpsideDown:
            newSize = CGSize(width: size.height, height: size.width)
            sendlog(message: "[旋轉時間軸] 直向:\(size) → \(videoSettings)")

        default:
            newSize = CGSize(width: size.height, height: size.width)
            sendlog(message: "[旋轉時間軸] 橫向:\(size) → \(videoSettings)")


            break;
        }

        // 如果上次已經設過這個 avOrientation，就不用再設

        if avOrientation != lastVideoOrientation {
            lastVideoOrientation = avOrientation
            await mediaMixer.setVideoOrientation(avOrientation)
            sendlog(message: "更新方向: \(orientation) -> \(avOrientation)")

        }

        if videoSettings.videoSize != newSize {

            sendlog(message: "NewSize:\(newSize) - Old:\(videoSettings)")

            videoSettings.videoSize = newSize
            try? await rtmpStream.setVideoSettings(videoSettings)

            await rtmpStream.restartVideoEncoding(reason: "video settings updated")

        }

    }

#endif


    var isStopping = false
    private var processorsInitialized = false

    func stopBroadcastWithError(_ message: String) {

        guard !isStopping else { return }
        isStopping = true

        let error = NSError(domain: "com.liveApp.broadcast",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: message])
        // 如果 broadcastEnd 是 async
           Task {
               sendlog(message: message)
               broadcastEnd(message: message)  // 等待清理完成
               await MainActor.run {
                   finishBroadcastWithError(error)

               }
           }

    }





    func prepareCompressionSession(){
        var compressionSession: VTCompressionSession?

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 1920,
            height: 1080,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compressionSession
        )

        if status == noErr {
            logger.info("✅ 建立成功: \(String(describing: compressionSession))")
        } else {
            logger.info("❌ 建立失敗: \(status)")
        }
        if let session = compressionSession {
            var supportedProps: CFDictionary?
            if VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &supportedProps) == noErr {

                if let props = supportedProps as? [String: Any] {
                            logger.debug("✅ Supported properties: \(props)")
                        } else {
                            logger.debug("⚠️ 無法轉換 CFDictionary")
                        }


            } else {
                logger.debug("❌ 無法取得 SupportedPropertyDictionary")
            }


        }
        compressionSession = nil

    }


    func setUserDefalutConfig(urlString:String = "rtmp://192.168.0.106/live" ,streamKey:String = "test")  {


        // MARK: Video dimensions
        ADWidth = RPConfig.shared.state.ADWidth
        ADHeight = RPConfig.shared.state.ADHeight

        // MARK: Out Video 寬高

        ODWidth = RPConfig.shared.state.ODWidth
        ODHeight = RPConfig.shared.state.ODHeight

        if ODWidth > 0 && ODHeight > 0 {
            DWidth = ODWidth
            DHeight = ODHeight

        } else if ADWidth > 0 && ADHeight > 0 {
            DWidth = ADWidth
            DHeight = ADHeight
        }


        sendlog(message:"ADWH:\(ADWidth)x\(ADHeight) ODWH:\(ODWidth)x\(ODHeight)")


        // MARK: Volume
        let newMicAddVolume = RPConfig.shared.state.MicVolumeAdd
        let newAppAddVolume = RPConfig.shared.state.AppVolumeAdd

        micAddVolume=Float(newMicAddVolume)
        appAddVolume=Float(newAppAddVolume)

        appVolume=Float(RPConfig.shared.state.AppVolume)
        micVolume=Float(RPConfig.shared.state.MicVolume)



        let safelogKey = fixlogSafeKey(streamKey)
        // 組成完整 RTMP URL
        let fullURLString = "\(urlString)/\(safelogKey)"


        // MARK: 是否在日誌Log mode由Socket內部處理


        sendlog(message: "🔹 推流 URL:\(fullURLString)\nApp:\(appVolume)  Mic:\(micVolume) AppAdd:\(appAddVolume) MicAdd:\(micAddVolume)")


    }


    /// 將共用偏好轉成 VideoToolbox ProfileLevel；H.264 Level 由系統或明確選項決定。
    func profileLevelString() -> String {
        let config = RPConfig.shared.state
        if config.videoCodec == "HEVC" {
            switch config.hevcLevel {
            case "Main":
                return kVTProfileLevel_HEVC_Main_AutoLevel as String
            case "Main10":
                return kVTProfileLevel_HEVC_Main10_AutoLevel as String
            case "Main42210":
                return kVTProfileLevel_HEVC_Main42210_AutoLevel as String
            default:
                return kVTProfileLevel_HEVC_Main_AutoLevel as String
            }
        }
        return H264EncodingProfile.resolve(config.h264level)
    }

    // MARK: 套用所有視訊設定 主要用於初始化或重新配置視訊流
    /// 套用完整編碼設定；回傳成功後才可交付首幀，失敗不沿用預設尺寸。
    @discardableResult
    func applyAllVideoSettings(width: Int, height: Int, stream: RTMPStream? = nil, setSize: Bool = true) async -> Bool {
        guard let target = stream ?? rtmpStream else { return false }
        var videoSettings = await target.videoSettings

        let dimensions = RPConfig.shared.state
        sendlog(message: "[ReplayVideoConfiguration] stage=requested source=\(width)x\(height) intermediate=\(dimensions.ADWidth)x\(dimensions.ADHeight) output=\(dimensions.ODWidth)x\(dimensions.ODHeight) rotation=\(dimensions.Rotate) socket=\(RPConfig.shared.enableSocketLog)")
        let profilelvl = profileLevelString()
        videoSettings.profileLevel = profilelvl
        let useCAVLC = RPConfig.shared.state.h264useCAVLC
        let speedPriority = RPConfig.shared.state.vtSpeedPriority
        // Baseline 不使用 CABAC；CAVLC 開關只控制 entropy，不再連帶改 VT 速度策略。
        videoSettings.h264EntropyMode = (useCAVLC || profilelvl.contains("Baseline")) ? "cavlc" : nil
        let scaling = VideoScalingMode.stored(SharedDefaults.group?.string(forKey: "videoScalingMode"))
        videoSettings.scalingMode = scaling.haishinKitMode

        if setSize {
            let geometry = resolvedStreamGeometry(source: CGSize(width: width, height: height))
            await mediaMixer.setVideoOrientation(geometry.orientation == .portrait ? .portrait : .landscapeRight)
            videoSettings.videoSize = geometry.encoderSize
        }


        let mode = min(RPConfig.shared.state.BitRateMode, 2)
        switch mode {
        case 0:
            videoSettings.bitRateMode = .average
        case 1:
            videoSettings.bitRateMode = .constant
        case 2:
            videoSettings.bitRateMode = .variable
        default:
            videoSettings.bitRateMode = .average
        }

        let keyFramePolicy = KeyFrameIntervalPolicy.resolve(
            rawValue: RPConfig.shared.state.KeyFrameInterval)
        videoSettings.maxKeyFrameIntervalDuration = keyFramePolicy.duration

        videoSettings.isLowLatencyRateControlEnabled = RPConfig.shared.state.isLowLatencyRateControlEnabled
        videoSettings.bitRate = RPConfig.shared.state.BitRate

        videoSettings.allowFrameReordering = RPConfig.shared.state.allowFrameReordering

        let bufferPolicy = VideoBufferPolicy.resolve(
            rawValue: RPConfig.shared.state.BufferCount)
        videoSettings.maxFrameDelayCount = bufferPolicy.maxFrameDelayCount


        videoSettings.adaptiveFrameThrottle = speedPriority
        videoSettings.prioritizeEncodingSpeedOverQuality = speedPriority
        if useCAVLC || speedPriority {
            sendlog(message: "VT 設定 CAVLC=\(useCAVLC) speedPriority=\(speedPriority)")
        }


        let codec = RPConfig.shared.state.videoCodec
        if codec == "HEVC" {
            if videoSettings.bitRateMode == .average || videoSettings.bitRateMode == .constant {
                videoSettings.bitRateMode = .variable
            }
        }

        do {
            try await target.setVideoSettings(videoSettings)
        } catch {
            sendlog(message: "[ReplayVideoConfiguration] stage=failed error=\(error)")
            return false
        }
        await target.restartVideoEncoding(reason: "video settings updated")
        let applied = await target.videoSettings
        sendlog(message: "[ReplayVideoConfiguration] stage=applied source=\(width)x\(height) encoder=\(Int(applied.videoSize.width))x\(Int(applied.videoSize.height)) codec=\(codec) bitrate=\(applied.bitRate) setSize=\(setSize)")
        return !setSize || applied.videoSize == videoSettings.videoSize
    }

    /// 與 ScreenCaptureKit 共用的尺寸／旋轉解析；OD 最終、AD 中間，旋轉不改寫 encoder size。
    private func resolvedStreamGeometry(source: CGSize? = nil) -> CaptureStreamGeometry {
        let state = RPConfig.shared.state
        return CaptureStreamGeometry.resolve(
            output: CGSize(width: state.ODWidth, height: state.ODHeight),
            intermediate: CGSize(width: state.ADWidth, height: state.ADHeight),
            source: source,
            rotation: CaptureStreamRotation(rawValue: state.Rotate) ?? .none,
            fixedCanvas: nil,
            fallback: CGSize(width: max(2, DWidth), height: max(2, DHeight)))
    }

    func configureVideo_init() async {
        // Video settings



        await mediaMixer.setSessionPreset(.inputPriority)

        // Video mixer passthrough
        var videoMixerSettings = await mediaMixer.videoMixerSettings
        videoMixerSettings.mode = .passthrough


        await mediaMixer.setVideoMixerSettings(videoMixerSettings)

        // 初始 buffer count（auto mode 下 videoSize 變更時會自動重算）
        let bufferPolicy = VideoBufferPolicy.resolve(
            rawValue: RPConfig.shared.state.BufferCount)
        await rtmpStream.setVideoInputBufferCounts(bufferPolicy.rawValue)
        let inputBuffer = VideoInputBufferSettings.load(from: SharedDefaults.group, source: .replayKit)
        await rtmpStream.setVideoInputBufferLimits(bytes: inputBuffer.budgetBytes,
                                                  duration: inputBuffer.duration)

        // 在 frame 到來前先用 socket 配置設定 encoder video size。
        // OD/odst 是最終畫布輸出；AD/dst 只作為 GPU 中間處理尺寸。
        var encoderW: Int
        var encoderH: Int
        if RPConfig.shared.state.ODWidth > 0 && RPConfig.shared.state.ODHeight > 0 {
            encoderW = RPConfig.shared.state.ODWidth
            encoderH = RPConfig.shared.state.ODHeight
        } else if RPConfig.shared.state.ADWidth > 0 && RPConfig.shared.state.ADHeight > 0 {
            encoderW = RPConfig.shared.state.ADWidth
            encoderH = RPConfig.shared.state.ADHeight
        } else if RPConfig.shared.enableSocketLog {
            encoderW = 0
            encoderH = 0
            sendlog(message: "socket 模式未取得尺寸，跳過 App Group fallback")
        } else {
            // fallback: 讀取 App Group 中上次設定的值
            let outW = SharedDefaults.group?.integer(forKey: "odstW") ?? 0
            let outH = SharedDefaults.group?.integer(forKey: "odstH") ?? 0
            if outW > 0 && outH > 0 {
                encoderW = outW
                encoderH = outH
            } else {
                encoderW = SharedDefaults.group?.integer(forKey: "dstW") ?? 0
                encoderH = SharedDefaults.group?.integer(forKey: "dstH") ?? 0
            }
            if encoderW > 0 && encoderH > 0 {
                sendlog(message: "使用 UserDefaults fallback encoder: \(encoderW)x\(encoderH)")
            }
        }

        if encoderW > 0 && encoderH > 0 {
            guard await applyAllVideoSettings(width: encoderW, height: encoderH) else {
                stopBroadcastWithError("影片編碼設定失敗")
                return
            }
            sendlog(message: "預設影片尺寸: \(encoderW)x\(encoderH)")
        } else {
            // 碼率／編碼等設定仍須套用，尺寸留待首幀，不輸出預設 854×480。
            guard await applyAllVideoSettings(width: 0, height: 0, setSize: false) else {
                stopBroadcastWithError("影片編碼設定失敗")
                return
            }
            sendlog(message: "[ReplayVideoConfiguration] stage=awaitingSource mode=auto")
        }

    }
    func configureAudio() async {
        // Audio settings
        var audioSettings = CaptureMediaPipeline.audioSettings(
            from: await mediaMixer.audioMixerSettings, microphone: true)

        // App 軌同時作為混音時鐘與輸出格式；mic 關閉時不會再讓 App 變成非主軌而失去輸出。
        audioSettings.mainTrack = 0
        audioSettings.outputFormatTrack = 0

        if RPConfig.shared.state.enableEchoFix {

            audioSettings.isEchoCancellationEnabled = true // 使用原始啟用預設回音消除
            audioSettings.echoCancellationReferenceTrack = 0   // app（track 0）

            sendlog(message: "使用原始音訊 內建回音消除 Echo啟用")

        }



        var audioSet = await rtmpStream.audioSettings

        // 開播時讀取共用偏好；自動維持 RTMP 建議值，固定選項只改碼率。
        let audioBitrate = StreamAudioBitrate.load(from: SharedDefaults.group ?? .standard)
        audioSet.bitRate = audioBitrate.resolve(recommended: AudioCodecSettings.recommendedRtmpBitrate)
        audioSet.format = AudioCodecSettings.recommendedRtmpFormat

        do {
            try await rtmpStream.setAudioSettings(audioSet)
            sendlog(message: "Audio設定已套用: format=\(audioSet.format.audioDescription) bitrate=\(audioSet.bitRate / 1000)kbps policy=\(audioBitrate.rawValue)")
        } catch {
            sendlog(message: "Audio設定套用失敗: \(error)")
        }

        await mediaMixer.setAudioMixerSettings(audioSettings)

        // 初始值保留合法靜音；後續由串行同步器合併更新。
        var initial = await mediaMixer.audioMixerSettings
        initial.tracks[0]?.volume = Float(RPConfig.shared.state.AppVolume)
        initial.tracks[1]?.volume = Float(RPConfig.shared.state.MicVolume)
        await mediaMixer.setAudioMixerSettings(initial)



    }
    // MARK: Video Setting
    func configureMediaMixer() async {

        streamStataus = MyStreamBitRateStrategy(
            videoBitRate: RPConfig.shared.state.BitRate,
            audioBitRate: (await rtmpStream.audioSettings).bitRate
        )

        await rtmpStream.setBitRateStrategy(streamStataus)

        await mediaMixer.addOutput(rtmpStream)

        didConfigureAudio = false

    }


   // MARK: Process

    func initProcessors() {

        volumeNotifier = VolumeNotifier()
        sendlog(message: "[Init] volumeNotifier created")


        audioProcessor = AudioProcessor(
                mediaMixer: mediaMixer,
                volumeNotifier: volumeNotifier!,
                appAddVolume: appAddVolume,
                micAddVolume: micAddVolume,
                appVolume: appVolume,
                micVolume: micVolume,
                onAudioPage: RPConfig.shared.onAudioPage
            )
        sendlog(message: "[Init] audioProcessor created \(audioProcessor != nil)")

            videoProcessor = VideoFrameProcessor(
                mediaMixer: mediaMixer,
                sendlog: { message in
                    sendlog(message: message)
                }
            )
        sendlog(message: "[Init] videoProcessor created \(videoProcessor != nil)")







    }



    func rebuildAudio() {
        guard let notifier = volumeNotifier else {
            sendlog(message: "⚠️ rebuildAudio: volumeNotifier 為 nil，跳過重建")
            return
        }
        audioProcessor?.cleanup()
        audioProcessor = nil

        audioProcessor = AudioProcessor(
            mediaMixer: mediaMixer,
            volumeNotifier: notifier,
            appAddVolume: appAddVolume,
            micAddVolume: micAddVolume,
            appVolume: appVolume,
            micVolume: micVolume,
            onAudioPage: RPConfig.shared.onAudioPage
        )
        sendlog(message: "[Rebuild] audioProcessor 重建 \(audioProcessor != nil)")

    }
    func rebuildVideo() {
        videoProcessor?.cleanup()
        videoProcessor = nil

        videoProcessor = VideoFrameProcessor(
            mediaMixer: mediaMixer,
            sendlog: { message in
                sendlog(message: message)
            }
        )
        sendlog(message: "[Rebuild] videoProcessor 重建 \(videoProcessor != nil)")

    }

    // 統一「確保處理器存在且可用」的檢查與重建。
    // happy path：存在且 active → 直接處理。
    // recovery path：不存在（已 init）或非 active → rate-limit 重建（每秒至多一次），
    // 避免 GPU 持續逾時期間每幀都 new + cleanup 的 rebuild 風暴。
    private func ensureVideoProcessor(_ buffer: CMSampleBuffer, timing: CMSampleTimingInfo) {
        guard processorsInitialized, !isStopping, let stream = rtmpStream else { return }
        if !videoConfigurationGate.isReady {
            guard let image = buffer.imageBuffer else { return }
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            guard width > 0, height > 0, let token = videoConfigurationGate.begin() else { return }
            // 傳原始尺寸，統一解析一次旋轉；不可先交換寬高再交給 geometry。
            Task {
                let success = await applyAllVideoSettings(width: width, height: height, stream: stream)
                guard !isStopping, rtmpStream === stream else { return }
                videoConfigurationGate.finish(token, succeeded: success)
                if !success { stopBroadcastWithError("首幀影片尺寸設定失敗") }
            }
            return
        }

        if let vp = videoProcessor, vp.isActive {
            vp.process(buffer, originalTime: timing)
            return
        }

        guard processorsInitialized, !isStopping else { return }
        guard lastTimestamp.seconds > lastlogTime + logInterval else { return }
        lastlogTime = lastTimestamp.seconds

        if videoProcessor == nil {
            sendlog(message: "[Video] ⚠️ 進程不存在！ count:\(videoFrameCount)")
        } else {
            sendlog(message: "[Video] ⚠️ videoProcessor 非 active (GPU 連續逾時)，觸發 rebuild")
        }
        rebuildVideo()
    }

    // AudioProcessor.isActive 恆為 true（無 GPU 逾時機制），故不存在「存在但 inactive」分支。
    private func ensureAudioProcessor(_ buffer: CMSampleBuffer, trackType: AudioTrackType, timing: CMSampleTimingInfo) {
        if let ap = audioProcessor {
            ap.enqueue(buffer, trackType: trackType, originalTime: timing)
            return
        }

        guard processorsInitialized, !isStopping else { return }
        guard lastTimestamp.seconds > lastlogTimeAudio + logInterval else { return }
        lastlogTimeAudio = lastTimestamp.seconds

        sendlog(message: "[Audio] ⚠️ 進程不存在！ count:\(audioFrameCount)")
        rebuildAudio()
    }

    func startRTMP(url:String?,key:String?) async {

        // 設定重連回呼（取代 attemptReconnect）
        await rtmpConnection?.setReconnectEnabled(true)
        await rtmpConnection?.setOnReconnectStateChanged { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .started(let attempt, let maxAttempts):
                sendlog(message: "🔄 RTMP 正在重連 (第 \(attempt)/\(maxAttempts) 次)...")
                self.reconnectAttempt = attempt
                if attempt > 0 {
                    self.notifyReconnectStatus(.attempting, attempt: attempt)
                    self.isReconnecting = true
                }
            case .succeeded:
                sendlog(message: "🎉 RTMP 重連成功")
                self.reconnectAttempt = 0
                self.isReconnecting = false
                self.isSessionReady = true
                self.notifyReconnectStatus(.success)
                await self.mediaMixer.startRunning()
            case .failed(let error):
                sendlog(message: "RTMP 重連失敗 \(error)")
                if self.reconnectAttempt > 0 {
                    self.notifyReconnectStatus(.failed, attempt: self.reconnectAttempt)
                }
            case .exhausted:
                sendlog(message: "⚠️ RTMP 重連次數已達上限，停止直播")
                self.reconnectAttempt = 0
                self.isReconnecting = false
                self.notifyReconnectStatus(.exhausted)
                self.stopBroadcastWithError("RTMP 重連次數已達上限")
            }
        }

        do {

            guard let url = url ,let key = key else {
                stopBroadcastWithError("RTMP配置取得異常!")
                return
            }

            sendlog(message: "🔄 RTMP connect \(url)")
            let connectResult = try await rtmpConnection?.connect(url)
            sendlog(message: "🔄 RTMP connect 完成: \(connectResult?.description ?? "nil")")


            sendlog(message:"🎉 RTMP:\(url)/ KEY:\(fixlogSafeKey(key)) 連線成功",flush: true)

            if let conn = rtmpConnection {
                let supported = await rtmpStream.ensureVideoCodecSupported(by: conn)
                if !supported {
                    RPConfig.shared.state.videoCodec = "H264"
                    sendlog(message: "⚠️ HEVC 不被 server 支援，自動降級為 H.264")
                    await applyAllVideoSettings(width: DWidth, height: DHeight, setSize: false)
                }
            }

            // step 4: 推流並標記 session ready（await publish，不吞錯誤、不佔用 MainActor）
            sendlog(message: "🔄 RTMP publish \(fixlogSafeKey(key))")

            do {
                _ = try await rtmpStream.publish(key)

                await MainActor.run { self.isSessionReady = true }

                sendlog(message: "🎉 RTMP 推流成功", flush: true)
                logger.info("🎉 RTMP 推流成功")

                self.reconnectAttempt = 0
                self.isReconnecting = false
                self.notifyReconnectStatus(.success)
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

    func notifyReconnectStatus(_ status: ReconnectStatus, attempt: Int = 0) {
        let payload: [String: Any] = [
            "type": "reconnectStatus",
            "status": status.rawValue,
            "attempt": attempt
        ]
        SocketClient.shared.sendPayload(payload)
    }

    enum ReconnectStatus: String {
        case attempting
        case success
        case failed
        case exhausted
    }



    // MARK: 直播開始
    override func broadcastStarted(
        withSetupInfo setupInfo: [String : NSObject]?
    ) {
        guard captureLease == nil else { return }
        do { captureLease = try CaptureLease.acquire() }
        catch { finishBroadcastWithError(error); return }
        // User has requested to start the broadcast. Setup info from the UI extension can be suppdlied but optional.
        // Task已更命 priority default已棄用 -> 更名為 medium，避免在高優先級下阻塞其他任務

        // 從 setupInfo 取得 RTMP URL/Key（由 BroadcastSetupUI 傳入），作為 socket config 的備用
        let setupRTMPURL = setupInfo?["rtmpURL"] as? String
        let setupRTMPKey = setupInfo?["rtmpKey"] as? String
        if let url = setupRTMPURL, let key = setupRTMPKey {
            sendlog(message: "SetupUI 提供 RTMP \(url) key:\(fixlogSafeKey(key))")
        }

        Task(priority: .medium) { [self] in

            //進行Socket初始化
            SocketClient.shared.connect()
            SocketClient.shared.sendLog(message: "直播開始，初始化Socket連線")

            logger.info("運行通知")

            // 先關閉，等 socket 配置套用後再開啟
            self.needVideoConfiguration = false
            self.needAudioConfiguration = true
            self.isBroadcasting = true
            self.isStopping = false


            //self.prepareCompressionSession()


            // 同時發出兩個請求 (最多重試 3 次，不 sleep 避免 extension 超時)
            var result = await SocketClient.shared.requestRTMPKEYAndLog()
            for _ in 0..<2 where !result {
                sendlog(message: "Socket 請求失敗，立即重試...")
                result = await SocketClient.shared.requestRTMPKEYAndLog()
            }

            // 如果 socket 失敗但 setupInfo 有提供，直接用 setupInfo 的值
            if !result, let url = setupRTMPURL, let key = setupRTMPKey {
                sendlog(message: "Socket 失敗，使用 SetupUI 提供的 RTMP 設定")
                RPConfig.shared.updateState(RTMPURL: url, RTMPKey: key)
                result = true
            }

            logger.debug("Final result -> RTMP & LogConfig: \(result)")

            sendlog(
                message:"Final result -> RTMP & LogConfig: \(result)",
            )

            guard result else {
                let msg = "Socket 請求失敗，無法取得推流設定"
                sendlog(message: msg)
                self.stopBroadcastWithError(msg)
                return
            }

            // 🔹 從 Socket 拿 RTMP 設定
            self.rtmpURL = RPConfig.shared.state.RTMPURL
            self.rtmpKey = RPConfig.shared.state.RTMPKey
            sendlog(message: "使用 RTMP \(self.rtmpURL ?? "nil") key:\(fixlogSafeKey(self.rtmpKey ?? "nil"))")

            self.setUserDefalutConfig(
                urlString: self.rtmpURL ?? "rtmp://192.168.0.242/live",
                streamKey: self.rtmpKey ?? "test"
            )


                logger.debug("✅ RTMP設定: \(String(describing: self.rtmpURL)) \(String(describing: self.rtmpKey))")

                sendlog(message:"✅App:\(self.appVolume)  Mic:\(self.micVolume) AppAdd:\(self.appAddVolume) MicAdd:\(self.micAddVolume)")

                // socket 收完所有參數後才建立連線
                let enh = RPConfig.shared.state.useEnhancedRTMP
                self.rtmpConnection = RTMPConnection(useEnhancedRTMP: enh,minimumLogLevel: RPConfig.shared.state.enableRTMPLog ? .debug : .warn)
                self.rtmpStream = RTMPStream(connection: self.rtmpConnection!)

                // 包含底層低頻 publish timeline；診斷開關於開始推流前啟用。
                let logSecrets = [self.rtmpURL ?? "", self.rtmpKey ?? ""]
                await self.rtmpConnection?.setOnLog { event in
                    guard StreamLogPolicy.transport(event.level, always: event.always,
                        detailed: RPConfig.shared.state.enableRTMPLog) else { return }
                    let detail = StreamLogPolicy.sanitize(event.message + " " + (event.detail ?? ""), secrets: logSecrets)
                    StreamLogReceiver.shared.enqueue(title: "HaishinKit", message: "[RTMP] \(event.level) \(detail)")
                }

                self.videoConfigurationGate.reset()
                self.lastConfiguredSize = nil

                self.needVideoConfiguration = false
                self.needsReplayKitDimensionReport = true

                await self.configureVideo_init()
                guard !self.isStopping else { return }
                await self.configureAudio()
                await self.configureMediaMixer()
                let diagnosticsProbe = StreamDiagnosticsProbe()
                self.streamDiagnosticsProbe = diagnosticsProbe
                await self.mediaMixer.addOutput(diagnosticsProbe)
                self.streamDiagnosticsTask?.cancel()
                let diagnosticsStream = self.rtmpStream!
                let diagnosticsConnection = self.rtmpConnection!
                self.streamDiagnosticsTask = Task {
                    var lastVideoFormat: String?
                    while !Task.isCancelled {
                        var snapshot = await diagnosticsProbe.snapshot(source: "ReplayKit", stream: diagnosticsStream, connection: diagnosticsConnection)
                        guard !Task.isCancelled else { return }
                        if let processing = await self.videoProcessor?.processingSnapshot() {
                            snapshot.videoProcessing = processing.summary
                            snapshot.videoProcessingLoad = processing.load
                            snapshot.videoProcessingLoadKind = "metalInFlight"
                            sendlog(message: "[ReplayVideoProcessing] \(processing.summary) busyPercent=\(processing.load.map { String($0.busyPercent) } ?? "unknown")")
                        }
                        let audio = await self.mediaMixer.audioPipelineDiagnostics()
                        for track in audio.tracks {
                            let previousSequence = self.lastAudioGapSequence[track.trackId] ?? 0
                            for gap in track.gapEvents where gap.sequence > previousSequence {
                                sendlog(message: "[CaptureAudioGap] source=ReplayKit track=\(track.trackId) sequence=\(gap.sequence) previousPTS=\(gap.previousPTS) currentPTS=\(gap.currentPTS) gapSamples=\(gap.gapSamples) mode=\(gap.mode) bufferedBefore=\(gap.bufferedBefore) bufferedAfter=\(gap.bufferedAfter) dropped=\(gap.droppedSamples)")
                            }
                            if let last = track.gapEvents.last?.sequence {
                                self.lastAudioGapSequence[track.trackId] = max(previousSequence, last)
                            }
                        }
                        snapshot.audioTracks = StreamDiagnosticsSnapshot.audioTrackDiagnostics(
                            from: audio.tracks)
                        if let encoded = snapshot.encoding?.video {
                            let format = "\(encoded.width)x\(encoded.height)"
                            if format != lastVideoFormat {
                                lastVideoFormat = format
                                sendlog(message: "[ReplayVideoConfiguration] stage=encoded actual=\(format) settings=\(snapshot.videoSettings ?? "unknown") mixer=\(snapshot.mixerVideo ?? "unknown")")
                            }
                        }
                        SocketClient.shared.sendStreamDiagnostics(snapshot)
                        do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                    }
                }

                await Task.yield()

                sendlog(message:"✅ MediaMixer 配置完成")

                logger.info("✅ MediaMixer 配置完成")


                // configureVideo_init() 已套用完整 videoSettings，此處僅 log 確認
                let publishSize = await self.rtmpStream.videoSettings.videoSize
                sendlog(message: "RTMP Publish 前 videoSize: \(Int(publishSize.width))x\(Int(publishSize.height))")

                // 先初始化 Processor，確保音視頻管線在 RTMP 連線前準備就緒
                self.initProcessors()
                self.processorsInitialized = true
                await volumeSync.start()
                SocketClient.shared.onPageStateChanged = { [weak self] key, value in
                    if key == "onAudioPage", let boolVal = value as? Bool {
                        RPConfig.shared.onAudioPage = boolVal
                        self?.audioProcessor?.updatePage(status: boolVal)
                    }
                }
                SocketClient.shared.onAudioConfigChanged = { [weak self] micGain, echoFix, noiseFix, agcFix, metalAudio in
                    self?.audioProcessor?.updateAudioState(
                        micGain: micGain,
                        echoFix: echoFix,
                        noiseFix: noiseFix,
                        agcFix: agcFix,
                        metalAudio: metalAudio
                    )
                }
                sendlog(message:"✅ Processor 初始化完成 audio:\(self.audioProcessor != nil) video:\(self.videoProcessor != nil)")
                logger.info("✅ Processor 初始化完成")

                // 先啟動 MediaMixer，避免連線失敗時整條管線停擺
                // 隔離 HaishinKit 內部 Task 的 stack 壓力
                Task {
                    await mediaMixer.startRunning()
                    sendlog(message:"✅ MediaMixer 已啟動")

                    let url = self.rtmpURL
                    let key = self.rtmpKey

                    await self.startRTMP(url: url, key: key)

                }




                self.isInitialSyncDone = true
                sendlog(message: "Socket初始配置完成")



            }



    }


    // MARK: 直播暫停
    override func broadcastPaused() {
        isBroadcastPaused = true
        pausedAt = Date()
        sendlog(message: "⏸️ 廣播暫停（進入背景）")
    }

    // MARK: 直播恢復
    override func broadcastResumed() {
        isBroadcastPaused = false
        sendlog(message: "📹 廣播恢復（前景）")

        guard isSessionReady, !isStopping else { return }

        let pauseDuration = pausedAt.map { Date().timeIntervalSince($0) } ?? 0
        pausedAt = nil

        Task(priority: .medium) { [weak self] in
            guard let self else { return }

            // 確保 Socket 連線（背景時可能斷開）
            SocketClient.shared.connect()

            // 重啓 MediaMixer（若被系統暫停）
            if !(await mediaMixer.isRunning) {
                await mediaMixer.startRunning()
                sendlog(message: "📹 MediaMixer 已重新啟動")
            }

            // ReplayKit resume 是明確的 lifecycle 邊界；不要用同值 setVideoSettings
            // 依賴 settings diff 副作用，直接要求底層重接 video publish pipeline。
            if let stream = rtmpStream {
                await stream.restartVideoEncoding(
                    reason: "broadcast resumed after \(String(format: "%.1f", pauseDuration))s"
                )
                sendlog(message: "📹 Video pipeline 已恢復（暫停 \(String(format: "%.1f", pauseDuration))s）")
            }

            // video processor 只在真的失效時重建
            if videoProcessor == nil || videoProcessor?.isActive != true {
                rebuildVideo()
            }
        }
    }

    private var isBroadcasting = false
    private var isBroadcastPaused = false
    private var pausedAt: Date?
    private var isReconnecting = false
    private var reconnectAttempt = 0

    // MARK: 直播結束處理
    private var broadcastEndTask: Task<Void, Never>?

    func broadcastEnd(message: String = "正常結束") {
        // ReplayKit 可能在 async 收尾前就結束 extension；observer 必須同步移除。
        removeObservers()
        Task { await volumeSync.stop() }
        guard captureLease != nil else { return }
        guard broadcastEndTask == nil else { return }
        sendlog(message: "[RTMP] \(message)")
        broadcastEndTask = Task { [weak self] in
            guard let self else { return }
            isStopping = true
            isBroadcasting = false
            isInitialSyncDone = false
            reconnectAttempt = 0
            isReconnecting = false

            streamDiagnosticsTask?.cancel()
            streamDiagnosticsTask = nil
            if let streamDiagnosticsProbe { await mediaMixer.removeOutput(streamDiagnosticsProbe) }
            streamDiagnosticsProbe = nil
            SocketClient.shared.sendStreamEnd()

            isSessionReady = false

            // 1. 關閉串流：停 codec + 送出 closeStream 指令

            if let stream = rtmpStream {
                _ = try? await stream.close()
                await mediaMixer.removeOutput(stream)
            }

            await mediaMixer.stopRunning()

            // 3. 最後關RTMP 連接
            _ = try? await rtmpConnection?.close()



            videoProcessor?.cleanup()
            audioProcessor?.cleanup()

            videoProcessor = nil
            audioProcessor = nil

            volumeNotifier = nil
            self.captureLease = nil

        }

        LogManager.shared.forceFlush()
    }


    override func broadcastFinished() {

        broadcastEnd()

    }




    // MARK: 內部已配置處理
    private var didConfigureAudio = true


    var ReplyKitW = 0
    var ReplyKitH = 0

    /// 根據解析度與幀率選擇對應 H.264 High Profile Level

    // MARK: - Video Configuration 可能未使用
    private func configureVideoUnsafe(dims: CMVideoDimensions) {

        let width = Int(dims.width)
        let height = Int(dims.height)

        let SharedW:Int = SharedDefaults.group?
            .integer(forKey: "ReplyKitWidth") ?? 0
        let SharedH:Int = SharedDefaults.group?
            .integer(forKey: "ReplyKitHeight") ?? 0

        logger.debug("Width+H ReplyKit:\(height)x\(width)")
        logger.debug("Shared \(SharedW)x\(SharedH)")

        // 寬高是反的 height = width -- width = height

        ReplyKitW = height
        ReplyKitH = width

        if RPConfig.shared.enableSocketLog {


                SocketClient.shared
                    .sendSettings(
                        key: "ReplyKitWidth",
                        value: height
                    )

                SocketClient.shared
                .sendSettings(
                    key: "ReplyKitHeight",
                    value: width
                )

            } else {

                if SharedW != height {

                    SharedDefaults.group?.set(height, forKey: "ReplyKitWidth")
                }

                if SharedH != width  {
                    SharedDefaults.group?.set(width, forKey: "ReplyKitHeight")
                }

            }





        let geometry = resolvedStreamGeometry(source: CGSize(width: width, height: height))
        let newSize = geometry.encoderSize
        Task {
            await mediaMixer.setVideoOrientation(geometry.orientation == .portrait ? .portrait : .landscapeRight)
        }

        let dimsCopy = (Int(newSize.width), Int(newSize.height))
        Task {
            await applyAllVideoSettings(width: width, height: height)
        }
        lastConfiguredSize = newSize

        sendlog(message: "Video 拿到畫面 source=\(width)x\(height) encoder=\(dimsCopy.0)x\(dimsCopy.1) capture=\(Int(geometry.captureBufferSize.width))x\(Int(geometry.captureBufferSize.height)) rotation=\(geometry.rotation)")
    }

    var lastlogTime : Double = 0.0
    var lastlogTimeAudio : Double = 0.0
    var logInterval : CFTimeInterval = 1.0
    var logIntervalDetail : CFTimeInterval = 5.0
    var videoFrameCount: Int = 0
    var audioFrameCount: Int = 0
    var lastDetailLogTime: Double = 0.0

    /// 只用於 broadcastStarted 的音訊缺口事件去重，與 AHealth 的統計分開。
    private var lastAudioGapSequence: [UInt8: UInt64] = [:]

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {



        guard sampleBuffer.dataReadiness == .ready else {
            sendlog(message:"ReplyKIT數據流未就緒")
            return
        }

        // 這裡的 sampleBuffer 是 ReplayKit 給的原始幀數據，還沒有經過我們的處理器修改
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        let duration = CMSampleBufferGetDuration(sampleBuffer)

        let timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: timestamp,
            decodeTimeStamp: CMTime.invalid
        )


        lastTimestamp = timing.presentationTimeStamp

        switch sampleBufferType {
        case .video:

            if needVideoConfiguration || needsReplayKitDimensionReport {
                let formatDesc = sampleBuffer.formatDescription
                let dims = formatDesc.map(CMVideoFormatDescriptionGetDimensions) ?? CMVideoDimensions(width: 0, height: 0)

                if let orientationValue = CMGetAttachment(
                    sampleBuffer,
                    key: RPVideoSampleOrientationKey as CFString,
                    attachmentModeOut: nil
                ) as? NSNumber {
                    sendlog(message: "ReplayKit 當前畫面方向: \(orientationValue)")
                }

                if dims.width > 0 && dims.height > 0 {
                    let w = Int(dims.width)
                    let h = Int(dims.height)

                    ReplyKitW = h; ReplyKitH = w

                    if RPConfig.shared.enableSocketLog {
                        SocketClient.shared.sendSettings(key: "ReplyKitWidth", value: h)
                        SocketClient.shared.sendSettings(key: "ReplyKitHeight", value: w)
                    } else {

                        let SharedW = SharedDefaults.group?.integer(forKey: "ReplyKitWidth") ?? 0
                        let SharedH = SharedDefaults.group?.integer(forKey: "ReplyKitHeight") ?? 0

                        logger.debug("Width+H ReplyKit:\(h)x\(w)")
                        logger.debug("Shared \(SharedW)x\(SharedH)")


                        if SharedW != h { SharedDefaults.group?.set(h, forKey: "ReplyKitWidth") }
                        if SharedH != w { SharedDefaults.group?.set(w, forKey: "ReplyKitHeight") }
                    }
                    if needVideoConfiguration {
                        videoConfigurationGate.reset()
                    }
                    needVideoConfiguration = false
                    needsReplayKitDimensionReport = false
                }

                // 無效尺寸保留旗標，等待下一個有效來源影格。




            }

            videoFrameCount += 1
            videoHealth.record(timestamp: timestamp, frameCount: videoFrameCount, processor: videoProcessor)

            // ✅ 強制診斷日誌：每 1500 幀或首幀輸出，不依賴 enablePipelineLog
            if videoFrameCount % 1500 == 0 {
                let sinceStart = timestamp.seconds
                let p = videoProcessor
                let ps = p?.stateSnapshot()
                let vpState = ps.map { $0.isActive ? "Y" : "INACT." } ?? "N"
                sendlog(message: "[VFrame] #\(videoFrameCount) PTS:\(String(format:"%.3f",sinceStart))s rdy:\(sampleBuffer.dataReadiness == .ready) vp:\(vpState) init:\(processorsInitialized) drop:\(ps?.droppedCount ?? 0) proc:\(ps?.processedCount ?? 0)")
            } else if RPConfig.shared.enablePipelineLog, videoFrameCount % 600 == 0 {
                let sinceStart = timestamp.seconds
                let p = videoProcessor
                let ps = p?.stateSnapshot()
                sendlog(message: "[Video流水] #\(videoFrameCount) PTS:\(String(format:"%.3f",sinceStart))s vp:\(ps != nil ? "Y" : "N") init:\(processorsInitialized) drop:\(ps?.droppedCount ?? 0) proc:\(ps?.processedCount ?? 0)")
            }


            ensureVideoProcessor(sampleBuffer, timing: timing)





            break



        case .audioApp, .audioMic:

                let trackType: AudioTrackType = (sampleBufferType == .audioApp) ? .app : .mic

                audioFrameCount += 1
                audioFormatLogger.record(sampleBuffer, trackType: trackType)
                audioHealth.record(trackType: trackType, timing: timing, mixer: mediaMixer)

                //安全日誌：每 1500 幀或首幀輸出，不依賴 enablePipelineLog
                if audioFrameCount % 1500 == 0 {
                    let sinceStart = timestamp.seconds
                    sendlog(message: "[AudioFRAME] #\(audioFrameCount) track:\(trackType) PTS:\(String(format:"%.3f",sinceStart))s ready:\(sampleBuffer.dataReadiness == .ready) ap:\(audioProcessor != nil ? (audioProcessor!.isActive ? "Y" : "INACTIVE") : "N") init:\(processorsInitialized)")
                } else if RPConfig.shared.enablePipelineLog, audioFrameCount % 600 == 0 {
                    let sinceStart = timestamp.seconds
                    sendlog(message: "[Audio流水] #\(audioFrameCount) track:\(trackType) PTS:\(String(format:"%.3f",sinceStart))s proc:\(audioProcessor != nil ? "Y" : "N") init:\(processorsInitialized)")

                }



                if needAudioConfiguration  && !didConfigureAudio {
                    didConfigureAudio = true
                    needAudioConfiguration = false

                    sendlog(message: "音訊有效!")

                }


                ensureAudioProcessor(sampleBuffer, trackType: trackType, timing: timing)







            break


        @unknown default:
            sendlog(message: "Unknown SampleBuffer Type!")

        }
    }

    private func updateLogPageState() {
        if RPConfig.isSideload, RPConfig.shared.enableSocketLog {
            Task {
                let sharedValue = SharedDefaults.group?.bool(forKey: "onlogPage") ?? false
                let logPage: Bool
                if let raw = try? await SocketClient.shared.requestSet(for: "onlogPage", type: "Bool") {
                    logPage = (raw as? Bool) ?? sharedValue
                } else {
                    logPage = sharedValue
                }
                applyLogPage(logPage)
            }
        } else {
            applyLogPage(SharedDefaults.group?.bool(forKey: "onlogPage") ?? false)
        }
    }

    private func applyLogPage(_ logPage: Bool) {
        RPConfig.shared.onLogPage = logPage
        if logPage {
            LogManager.shared.setupFlushTimer()
        } else {
            LogManager.shared.discardBuffer()
        }
    }
}

private extension VideoScalingMode {
    var haishinKitMode: VideoCodecSettings.ScalingMode {
        switch self {
        case .letterbox: return .letterbox
        case .trim: return .trim
        case .normal: return .normal
        }
    }
}
