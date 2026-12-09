import HaishinKit
import Testing
@testable import liveAPP

struct CaptureAudioRoutingPolicyTests {
    @Test func microphonePolicyUsesMicrophoneClockWhenMicrophoneExists() {
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: true,
            preference: .microphoneWhenAvailable)

        #expect(decision.mainTrack == 1)
        #expect(decision.outputFormatTrack == 0)
        #expect(decision.includesMicrophoneTrack)
    }

    @Test func microphonePolicyFallsBackToAppClockWithoutMicrophone() {
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: false,
            preference: .microphoneWhenAvailable)

        #expect(decision.mainTrack == 0)
        #expect(decision.outputFormatTrack == 0)
        #expect(!decision.includesMicrophoneTrack)
    }

    @Test func appClockPolicyKeepsBothTracksAndUsesAppClock() {
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: true,
            preference: .appTrack)

        #expect(decision.mainTrack == 0)
        #expect(decision.outputFormatTrack == 0)
        #expect(decision.includesMicrophoneTrack)
    }

    @Test func appClockPolicyUsesAppTrackWithoutMicrophone() {
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: false,
            preference: .appTrack)

        #expect(decision.mainTrack == 0)
        #expect(decision.outputFormatTrack == 0)
        #expect(!decision.includesMicrophoneTrack)
    }

    @Test func replyKitPreferenceKeepsAppClockWhileBuildingBothTracks() {
        let settings = CaptureMediaPipeline.audioSettings(
            from: AudioMixerSettings(),
            microphone: true,
            preference: .appTrack)

        #expect(settings.mainTrack == 0)
        #expect(settings.outputFormatTrack == 0)
        #expect(settings.tracks[0] != nil)
        #expect(settings.tracks[1] != nil)
    }
}
