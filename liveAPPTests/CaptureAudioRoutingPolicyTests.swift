import HaishinKit
import Testing
@testable import liveAPP

struct CaptureAudioRoutingPolicyTests {
    @Test("mic 存在時使用 mic 作為混音時鐘")
    func microphonePolicyUsesMicrophoneClockWhenMicrophoneExists() {
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: true,
            preference: .microphoneWhenAvailable)

        #expect(decision.mainTrack == 1)
        #expect(decision.outputFormatTrack == 0)
        #expect(decision.includesMicrophoneTrack)
    }

    @Test("mic 不存在時回退 App 作為混音時鐘")
    func microphonePolicyFallsBackToAppClockWithoutMicrophone() {
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: false,
            preference: .microphoneWhenAvailable)

        #expect(decision.mainTrack == 0)
        #expect(decision.outputFormatTrack == 0)
        #expect(!decision.includesMicrophoneTrack)
    }

    @Test("App 時鐘偏好保留兩軌並使用 App 作為混音時鐘")
    func appClockPolicyKeepsBothTracksAndUsesAppClock() {
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: true,
            preference: .appTrack)

        #expect(decision.mainTrack == 0)
        #expect(decision.outputFormatTrack == 0)
        #expect(decision.includesMicrophoneTrack)
    }

    @Test("App 時鐘偏好且無 mic 時只使用 App")
    func appClockPolicyUsesAppTrackWithoutMicrophone() {
        let decision = CaptureAudioRoutingPolicy.resolve(
            microphone: false,
            preference: .appTrack)

        #expect(decision.mainTrack == 0)
        #expect(decision.outputFormatTrack == 0)
        #expect(!decision.includesMicrophoneTrack)
    }

    @Test("ReplyKit 偏好建立兩軌並使用 mic 時鐘")
    func replyKitPreferenceUsesMicrophoneClockWhileBuildingBothTracks() {
        let settings = CaptureMediaPipeline.audioSettings(
            from: AudioMixerSettings(),
            microphone: true,
            preference: .microphoneWhenAvailable)

        #expect(settings.mainTrack == 1)
        #expect(settings.outputFormatTrack == 0)
        #expect(settings.tracks[0] != nil)
        #expect(settings.tracks[1] != nil)
    }
}
