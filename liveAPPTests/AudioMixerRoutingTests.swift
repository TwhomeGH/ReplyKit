import Foundation
import HaishinKit
import Testing
@testable import liveAPP

struct AudioMixerRoutingTests {
    @Test func microphoneBecomesMainClockWhenEnabled() {
        let settings = CaptureMediaPipeline.audioSettings(
            from: AudioMixerSettings(), microphone: true)

        #expect(settings.mainTrack == 1)
        #expect(settings.outputFormatTrack == 0)
        #expect(settings.sampleRate == 48_000)
        #expect(settings.channels == 2)
        #expect(settings.tracks[0] != nil)
        #expect(settings.tracks[1] != nil)
    }

    @Test func appTrackRemainsMainClockWithoutMicrophone() {
        let settings = CaptureMediaPipeline.audioSettings(
            from: AudioMixerSettings(), microphone: false)

        #expect(settings.mainTrack == 0)
        #expect(settings.outputFormatTrack == 0)
        #expect(settings.sampleRate == 48_000)
        #expect(settings.channels == 2)
        #expect(settings.tracks[0] != nil)
        #expect(settings.tracks[1] == nil)
    }


    @Test func outputSampleRateDefaultsTo48kAndAccepts44k() {
        let suite = "ReplyKitAudioSampleRateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(StreamAudioSampleRate.load(from: defaults) == .hz48000)

        defaults.set(StreamAudioSampleRate.hz44100.rawValue, forKey: StreamAudioSampleRate.storageKey)
        #expect(StreamAudioSampleRate.load(from: defaults) == .hz44100)
    }

    @Test func explicitOutputSampleRateIsCarriedToMixerSettings() {
        let settings = CaptureMediaPipeline.audioSettings(
            from: AudioMixerSettings(),
            microphone: true,
            outputSampleRate: StreamAudioSampleRate.hz44100.sampleRate)

        #expect(settings.sampleRate == 44_100)
        #expect(settings.channels == 2)
    }

    @Test func outputChannelsDefaultsToStereoAndAcceptsMono() {
        let suite = "ReplyKitAudioChannelsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(StreamAudioChannels.load(from: defaults) == .stereo)
        #expect(StreamAudioChannels.stereo.channels == 2)

        defaults.set(StreamAudioChannels.mono.rawValue, forKey: StreamAudioChannels.storageKey)
        #expect(StreamAudioChannels.load(from: defaults) == .mono)
        #expect(StreamAudioChannels.mono.channels == 1)

        let settings = CaptureMediaPipeline.audioSettings(
            from: AudioMixerSettings(),
            microphone: true,
            outputChannels: StreamAudioChannels.mono.channels)
        #expect(settings.channels == 1)
    }
}

/// 確認設備資訊能區分每個音軌的來源格式與轉換後格式。
struct StreamDiagnosticsAudioFormatTests {
    @Test func trackFormatsArePreserved() {
        let track = AudioPipelineDiagnostics.Track(
            trackId: 0,
            outputFrames: 0,
            resampleNoDataCount: 0,
            alignDroppedSamples: 0,
            alignInsertedSamples: 0,
            overflowDroppedSamples: 0,
            skipInsertedSamples: 0,
            ringBufferCounts: 0,
            alignFireCount: 0,
            lastAlignDiff: 0,
            converter: .init(inputFormat: "app 44100 Hz", outputFormat: "mixer 48000 Hz"))

        let mapped = StreamDiagnosticsSnapshot.audioTrackDiagnostics(from: [track])

        #expect(mapped.count == 1)
        #expect(mapped[0].inputFormat == "app 44100 Hz")
        #expect(mapped[0].outputFormat == "mixer 48000 Hz")
    }

    @Test func emptyFormatsRemainUnknown() {
        let track = AudioPipelineDiagnostics.Track(
            trackId: 1,
            outputFrames: 0,
            resampleNoDataCount: 0,
            alignDroppedSamples: 0,
            alignInsertedSamples: 0,
            overflowDroppedSamples: 0,
            skipInsertedSamples: 0,
            ringBufferCounts: 0,
            alignFireCount: 0,
            lastAlignDiff: 0,
            converter: .empty)

        let mapped = StreamDiagnosticsSnapshot.audioTrackDiagnostics(from: [track])

        #expect(mapped.count == 1)
        #expect(mapped[0].inputFormat == nil)
        #expect(mapped[0].outputFormat == nil)
    }
}
