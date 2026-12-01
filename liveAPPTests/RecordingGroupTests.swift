import CoreMedia
import Foundation
import Testing
@testable import liveAPP

/// 群組顯示與合併資格不依賴影片編碼器。
struct RecordingGroupTests {
    @Test func missingOrUnfinishedSegmentsCannotMerge() {
        let group = UUID()
        var first = LocalRecording(id: UUID(), created: Date())
        first.segmentGroup = group
        first.segmentNumber = 1
        first.transition(to: .ready)
        var third = LocalRecording(id: UUID(), created: Date())
        third.segmentGroup = group
        third.segmentNumber = 3
        third.transition(to: .ready)
        #expect(!RecordingGroup(id: group, items: [first, third]).canMerge)
        third.segmentNumber = 2
        #expect(RecordingGroup(id: group, items: [first, third]).canMerge)
        var pending = LocalRecording(id: UUID(), created: Date())
        pending.segmentGroup = group
        pending.segmentNumber = 2
        #expect(!RecordingGroup(id: group, items: [first, pending]).canMerge)
    }

    @Test func qualityIssueBlocksMergeEvenWhenSegmentsAreReady() {
        let group = UUID()
        var first = LocalRecording(id: UUID(), created: Date())
        first.segmentGroup = group
        first.segmentNumber = 1
        first.transition(to: .ready)
        first.qualityIssue = "影片尾端有缺口"
        var second = LocalRecording(id: UUID(), created: Date())
        second.segmentGroup = group
        second.segmentNumber = 2
        second.transition(to: .ready)
        #expect(!RecordingGroup(id: group, items: [first, second]).canMerge)
    }

    @Test func mergedOutputStaysInGroupWithoutDoubleCounting() {
        let group = UUID()
        var source = LocalRecording(id: UUID(), created: Date())
        source.segmentGroup = group
        source.segmentNumber = 1
        source.duration = 60
        source.bytes = 100
        var merged = LocalRecording(id: UUID(), created: Date())
        merged.mergedFromGroup = group
        merged.duration = 60
        merged.bytes = 100
        let groups = RecordingGroup.make([source, merged])
        #expect(groups.count == 1)
        #expect(groups.first?.items.count == 2)
        #expect(groups.first?.bytes == 100)
        #expect(groups.first?.duration == 60)
    }

    @Test func mergeClampsNegativeAudioPrimingToVideoStart() {
        let video = CMTimeRange(start: .zero, duration: CMTime(seconds: 143, preferredTimescale: 60000))
        let audio = CMTimeRange(start: CMTime(seconds: -1.023, preferredTimescale: 60000),
                                duration: CMTime(seconds: 145, preferredTimescale: 60000))
        let insertion = RecordingLibrary.audioInsertion(video: video, audio: audio)
        #expect(insertion.offset.seconds == 0)
        #expect(insertion.range.start.seconds == 0)
        #expect(abs(insertion.range.duration.seconds - 143) < 0.001)
    }

    @Test func mergeKeepsPositiveAudioOffset() {
        let video = CMTimeRange(start: .zero, duration: CMTime(seconds: 143, preferredTimescale: 60000))
        let audio = CMTimeRange(start: CMTime(seconds: 0.044, preferredTimescale: 60000),
                                duration: CMTime(seconds: 142, preferredTimescale: 60000))
        let insertion = RecordingLibrary.audioInsertion(video: video, audio: audio)
        #expect(abs(insertion.offset.seconds - 0.044) < 0.0001)
        #expect(abs(insertion.range.start.seconds - 0.044) < 0.0001)
        #expect(abs(insertion.range.duration.seconds - 142) < 0.001)
    }
}
