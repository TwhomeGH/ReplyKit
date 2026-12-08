// import Foundation
// import AVFoundation
// import RTMPHaishinKit


// ⚠️ 已停用（2025.06）
// 原因：HaishinKit 的 setVideoInputBufferCounts 僅為 stored property setter，
//       實際 buffering policy（AsyncStream.bufferingPolicy）在 stream 啟動時就已固定，
//       runtime 期間呼叫無效。buffer count 只需在初始化時設定一次即可。
// 保留此檔案以供日後 HaishinKit 版本若支援動態變更時參考。

// public final class AdaptiveVideoBufferManager {
//     private var currentBufferCount: Int
//     private var lastSetBufferCount: Int = -1
//     private var minBufferCount = 3
//     private var maxBufferCount = 5

//     private var lastFrameTime: CFTimeInterval = 0
//     private var frameIntervals: [CFTimeInterval] = []
//     private let maxSamples = 5

//     // MARK: EMA平均值
//     private var smoothedFPS: Double = 0
//     private let emaAlpha: Double = 0.2

//     private var lastAdjustTime: CFTimeInterval = 0
//     private let adjustInterval: CFTimeInterval = 1.0

//     private var lastStableFPS: Double = 0
//     private let hysteresisMargin: Double = 0.1

//     private var targetFPS: Double = 30.0
//     private let lowFPSThreshold: Double = 0.5
//     private let highFPSThreshold: Double = 1.05

//     private var useFixedTargetFPS = true
//     private let fixedTargetFPS: Double = 30.0

//     private var lastLogTime: CFTimeInterval = 0
//     private let logInterval: CFTimeInterval = 3.0

//     private var bufferPerformanceHistory: [Int: [Double]] = [:]
//     private let maxHistoryPerBuffer = 30

//     public init() {
//         let processorCount = ProcessInfo.processInfo.processorCount
//         if processorCount >= 8 {
//             currentBufferCount = 4
//         } else if processorCount >= 4 {
//             currentBufferCount = 3
//         } else {
//             currentBufferCount = 2
//         }
//         lastSetBufferCount = currentBufferCount
//     }

//     public func monitorFPSAndAdjust(
//         with sampleBuffer: CMSampleBuffer,
//         rtmpStream: RTMPStream,
//         sendlog: @escaping (String) -> Void
//     ) {
//         let now = CACurrentMediaTime()

//         var timingInfo = CMSampleTimingInfo()
//         if CMSampleBufferGetSampleTimingInfo(sampleBuffer, at: 0, timingInfoOut: &timingInfo) == noErr {
//             let duration = timingInfo.duration
//             if !useFixedTargetFPS, duration.seconds > 0 {
//                 targetFPS = 1.0 / duration.seconds
//             }
//         } else if useFixedTargetFPS {
//             targetFPS = fixedTargetFPS
//         }

//         let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
//         if lastFrameTime == 0 {
//             lastFrameTime = pts
//             return
//         }

//         let delta = pts - lastFrameTime
//         lastFrameTime = pts
//         guard delta > 0 else { return }

//         frameIntervals.append(delta)
//         if frameIntervals.count > maxSamples {
//             frameIntervals.removeFirst()
//         }

//         let avgDelta = frameIntervals.reduce(0, +) / Double(frameIntervals.count)
//         let fps = 1.0 / avgDelta
//         let variance = frameIntervals.reduce(0) { $0 + pow($1 - avgDelta, 2) } / Double(frameIntervals.count)
//         let stdDev = sqrt(variance)

//         if smoothedFPS == 0 {
//             smoothedFPS = fps
//         } else {
//             smoothedFPS = emaAlpha * fps + (1 - emaAlpha) * smoothedFPS

//             var history = bufferPerformanceHistory[currentBufferCount, default: []]
//             history.append(smoothedFPS)
//             if history.count > maxHistoryPerBuffer {
//                 history.removeFirst(history.count - maxHistoryPerBuffer)
//             }
//             bufferPerformanceHistory[currentBufferCount] = history
//         }

//         // 計算繪製延遲
//         let renderLatency = now - pts

//         if now - lastAdjustTime >= adjustInterval {
//             lastAdjustTime = now

//             let fpsDiff = abs(smoothedFPS - lastStableFPS)
//             var newBufferCount = currentBufferCount

//             if fpsDiff > targetFPS * hysteresisMargin || renderLatency > 0.2 || renderLatency < 0.05 {
//                 lastStableFPS = smoothedFPS

//                 if renderLatency > 0.2 || smoothedFPS < targetFPS * lowFPSThreshold {
//                     newBufferCount = min(currentBufferCount + 1, maxBufferCount)
//                 } else if renderLatency < 0.05 || smoothedFPS > targetFPS * highFPSThreshold {
//                     newBufferCount = max(currentBufferCount - 1, minBufferCount)
//                 }

//                 let filtered = bufferPerformanceHistory.filter { $0.value.count >= 3 }
//                 if let bestBuffer = filtered.max(by: { $0.value.average() < $1.value.average() })?.key,
//                    bestBuffer != newBufferCount {
//                     newBufferCount = bestBuffer
//                 }

//                 if newBufferCount != lastSetBufferCount {
//                     currentBufferCount = newBufferCount
//                     lastSetBufferCount = newBufferCount

//                     Task { [weak rtmpStream] in
//                         await rtmpStream?.setVideoInputBufferCounts(currentBufferCount)
//                     }
//                 }
//             }
//         }

//         if now - lastLogTime >= logInterval {
//             lastLogTime = now
//             let direction = (lastSetBufferCount > currentBufferCount) ? "↑" : (lastSetBufferCount < currentBufferCount) ? "↓" : "-"

//             sendlog("ReplyKit: FPS: \(Int(smoothedFPS)) latency: \(String(format: "%.3f", renderLatency)) stdDev: \(String(format: "%.3f", stdDev)) bufferCount: \(currentBufferCount) \(direction)")
//         }
//     }
// }

// private extension Array where Element == Double {
//     func average() -> Double {
//         guard !isEmpty else { return 0 }
//         return reduce(0, +) / Double(count)
//     }
// }
