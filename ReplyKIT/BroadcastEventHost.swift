import CoreGraphics
import Foundation
import HaishinKit
import RTMPHaishinKit

/// `BroadcastEventHandlers` 需要的宿主能力。
///
/// 只暴露事件處理真正會用到的狀態與操作，避免把整個 `SampleHandler` 傳進 collaborator。
protocol BroadcastEventHost: AnyObject, Sendable {
    var volumeSync: ReplayVolumeSynchronizer { get }
    var audioProcessor: AudioProcessor? { get }
    var processorsInitialized: Bool { get }
    var videoProcessor: VideoFrameProcessor? { get }
    var rtmpStream: RTMPStream! { get }
    var mediaMixer: MediaMixer { get }
    var needVideoConfiguration: Bool { get set }

    func applyRuntimeDebugConfig(_ config: RuntimeDebugConfig) async
    func resolveBool(_ key: String, fallback: Bool) async -> Bool
    func resolveInt(_ key: String, fallback: Int) async -> Int
    func resolvedStreamGeometry(source: CGSize?) -> CaptureStreamGeometry
    func applyVideoDimensions(trigger: String) async
    func updateLogPageState()
}
