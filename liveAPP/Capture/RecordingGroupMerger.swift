#if os(iOS)
import Foundation
@preconcurrency import AVFoundation

extension RecordingLibrary {
    /// 合併時把音軌裁到本段影片範圍，並回傳相對影片起點的插入偏移。
    /// 負的 `audio.start`（AAC priming／edit list）不能保留，否則第二段音訊
    /// 會被插到上一段尾巴之前，形成接縫重疊或倒退。
    nonisolated static func audioInsertion(video: CMTimeRange, audio: CMTimeRange) -> (range: CMTimeRange, offset: CMTime) {
        let start = max(video.start, audio.start)
        let end = min(video.start + video.duration, audio.start + audio.duration)
        guard end > start else { return (.zero, .zero) }
        return (CMTimeRange(start: start, duration: end - start), max(.zero, start - video.start))
    }

    /// 依序號合併完成片段，保留各音軌在片段內的時間偏移與所有來源檔案。
    /// - Parameter group: 原始片段共用的群組 ID。
    /// - Returns: 已驗證的新錄影 ID。
    /// - Throws: 群組不完整、格式不一致、檔案讀取或匯出失敗。
    @discardableResult
    func merge(group: UUID) async throws -> UUID {
        func failure(_ text: String) -> NSError {
            NSError(domain: "RecordingMerge", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
        }
        guard beginMerge(group) else { throw failure("此群組已在合併中。") }
        defer { endMerge(group) }
        guard let source = RecordingGroup.make(recordings).first(where: { $0.id == group }) else {
            throw failure("找不到可合併的錄影群組。")
        }
        if source.hasQualityIssue {
            throw failure("片段有影片缺口，直接合併會產生凍結區段；已保留原片段。")
        }
        guard source.canMerge else {
            throw failure("需要至少兩個已完成、序號連續且沒有影片缺口的片段，才能合併。")
        }
        // 同一個群組只保留一份合併產物；重複按合併或自動合併時重用既有結果，
        // 不再產生第二個內容相同但 UUID 不同的檔案。
        if let existing = source.merged,
           existing.created >= (source.segments.map(\.created).max() ?? .distantPast),
           FileManager.default.fileExists(atPath: fileURL(for: existing.id).path) {
            sendlog(message: "[RecordingMerge] group=\(group) output=\(existing.id) reused=true")
            return existing.id
        }
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw failure("無法建立合併軌道。")
        }
        var cursor = CMTime.zero
        var expectedSize: CGSize?
        var expectedTransform: CGAffineTransform?
        var expectedCodec: FourCharCode?
        var expectedAudioFormat: String?
        var hasAudio = false
        for item in source.segments.sorted(by: { ($0.segmentNumber ?? 0) < ($1.segmentNumber ?? 0) }) {
            let asset = AVURLAsset(url: fileURL(for: item.id))
            let duration = try await asset.load(.duration)
            guard duration.seconds.isFinite, duration.seconds > 0,
                  let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw failure("片段 \(item.segmentNumber ?? 0) 缺少有效視訊。")
            }
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let formats = try await track.load(.formatDescriptions)
            guard let format = formats.first else { throw failure("無法讀取片段編碼格式。") }
            let codec = CMFormatDescriptionGetMediaSubType(format)
            if let expectedSize, let expectedTransform, let expectedCodec {
                guard size == expectedSize, transform == expectedTransform, codec == expectedCodec else {
                    throw failure("片段尺寸、方向或編碼不同，無法直接合併。")
                }
            } else {
                expectedSize = size
                expectedTransform = transform
                expectedCodec = codec
                video.preferredTransform = transform
            }
            // 以影片時間軸作為合併長度；容器 duration 可能被較長的音訊尾巴撐大。
            // 直接用 asset.duration 會讓下一段影片在音訊尾巴之後才開始，造成邊界凍結／音畫偏移。
            let videoRange = try await track.load(.timeRange)
            guard videoRange.duration > .zero else {
                throw failure("片段 \(item.segmentNumber ?? 0) 的影片時間範圍無效。")
            }
            let videoStart = max(.zero, videoRange.start)
            let videoDuration = videoRange.duration
            let segmentRange = CMTimeRange(start: videoStart, duration: videoDuration)
            try video.insertTimeRange(segmentRange, of: track, at: cursor)
            if let sound = try await asset.loadTracks(withMediaType: .audio).first {
                let descriptions = try await sound.load(.formatDescriptions)
                guard let description = descriptions.first,
                      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
                    throw failure("片段缺少有效音訊格式。")
                }
                let signature = "\(asbd.pointee.mFormatID)/\(asbd.pointee.mSampleRate)/\(asbd.pointee.mChannelsPerFrame)"
                if let expectedAudioFormat, signature != expectedAudioFormat {
                    throw failure("片段音訊格式不同，無法直接合併。")
                }
                expectedAudioFormat = signature
                hasAudio = true
                // 音訊晚於影片時保留偏移；但裁到本段影片範圍，避免音訊尾巴
                // 推進合併時間軸，讓下一段影片與音訊錯位。
                let audioRange = CMTimeRangeGetIntersection(
                    try await sound.load(.timeRange), otherRange: segmentRange)
                if audioRange.duration > .zero {
                    // 片段音軌可能因 AAC priming／edit list 而回報負的
                    // timeRange.start；直接使用會把第二段音訊插到上一段尾巴之前，
                    // 形成接縫重疊或倒退。以影片起點裁掉前置音訊，永遠不插入
                    // 上一個片段的時間範圍。
                    let insertion = Self.audioInsertion(video: segmentRange, audio: audioRange)
                    sendlog(message: "[RecordingMerge] segment=\(item.segmentNumber ?? 0) videoStart=\(videoStart.seconds) videoDuration=\(videoDuration.seconds) audioStart=\(audioRange.start.seconds) audioDuration=\(audioRange.duration.seconds) insertOffset=\(insertion.offset.seconds)")
                    if insertion.range.duration > .zero {
                        try audio.insertTimeRange(insertion.range, of: sound, at: cursor + insertion.offset)
                    }
                }
            }
            cursor = cursor + videoDuration
        }
        let result = try create()
        do {
            try identifyMerged(result.id, group: group)
            update(result.id, phase: .finishing, duration: cursor.seconds, bytes: 0, message: "正在合併，原片段保留。")
            guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough),
                  exporter.supportedFileTypes.contains(.mp4) else { throw failure("此組片段不支援直接合併為 MP4。") }
            let destination = fileURL(for: result.id)
            exporter.outputURL = destination
            exporter.outputFileType = .mp4
            await exporter.export()
            guard exporter.status == .completed else { throw exporter.error ?? failure("合併匯出失敗。") }
            let output = AVURLAsset(url: destination)
            let duration = try await output.load(.duration)
            guard try await output.load(.isPlayable), duration.seconds.isFinite,
                  abs(duration.seconds - cursor.seconds) < 0.5,
                  !(try await output.loadTracks(withMediaType: .video)).isEmpty else {
                throw failure("合併結果驗證失敗，原片段仍保留。")
            }
            if hasAudio, try await output.loadTracks(withMediaType: .audio).isEmpty {
                throw failure("合併結果缺少音訊，原片段仍保留。")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            guard let bytes = (attributes[.size] as? NSNumber)?.int64Value, bytes > 0 else {
                throw failure("合併產物大小無效。")
            }
            update(result.id, phase: .ready, duration: duration.seconds, bytes: bytes, message: "整場合併影片；原片段已保留。")
            sendlog(message: "[RecordingMerge] group=\(group) output=\(result.id) segments=\(source.segmentCount) bytes=\(bytes) path=\(destination.path)")
            return result.id
        } catch {
            update(result.id, phase: .failed, duration: 0, bytes: 0, message: error.localizedDescription)
            errorMessage = "合併失敗：" + error.localizedDescription
            sendlog(message: "[RecordingMerge] group=\(group) failed=\(error)")
            throw error
        }
    }
}
#endif
