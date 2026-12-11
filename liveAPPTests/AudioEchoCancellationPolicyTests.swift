import Testing
@testable import liveAPP

struct AudioEchoCancellationPolicyTests {
    @Test func replayKitOriginalUsesMixerAEC() {
        #expect(AudioEchoCancellationPolicy.resolve(
            path: .replayKit,
            useOriginalAudio: true,
            echoCancellationEnabled: true) == .haishinKitMixer)
    }

    @Test func replayKitDSPUsesReplyKitAECOnly() {
        #expect(AudioEchoCancellationPolicy.resolve(
            path: .replayKit,
            useOriginalAudio: false,
            echoCancellationEnabled: true) == .replayKitDSP)
    }

    @Test func disabledAECIsNoneOnEveryPath() {
        #expect(AudioEchoCancellationPolicy.resolve(
            path: .replayKit,
            useOriginalAudio: true,
            echoCancellationEnabled: false) == .none)
        #expect(AudioEchoCancellationPolicy.resolve(
            path: .replayKit,
            useOriginalAudio: false,
            echoCancellationEnabled: false) == .none)
    }

    @Test func screenCaptureKitHasNoReplayKitAEC() {
        #expect(AudioEchoCancellationPolicy.resolve(
            path: .screenCaptureKit,
            useOriginalAudio: true,
            echoCancellationEnabled: true) == .none)
        #expect(AudioEchoCancellationPolicy.resolve(
            path: .screenCaptureKit,
            useOriginalAudio: false,
            echoCancellationEnabled: true) == .none)
    }
}
