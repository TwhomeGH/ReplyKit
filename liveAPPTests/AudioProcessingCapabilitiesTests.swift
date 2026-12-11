import Testing
@testable import liveAPP

struct AudioProcessingCapabilitiesTests {
    @Test func screenCaptureKitDisablesReplayKitControls() {
        let value = AudioProcessingCapabilities.resolve(
            path: .screenCaptureKit,
            usesOriginalAudio: true,
            echoCancellationEnabled: true)
        #expect(!value.supportsOriginalToggle)
        #expect(!value.supportsEchoCancellationToggle)
        #expect(!value.supportsDSP)
        #expect(!value.supportsDSPControls)
        #expect(value.echoEngine == .none)
    }

    @Test func replayKitOriginalKeepsEchoButDisablesDSPControls() {
        let value = AudioProcessingCapabilities.resolve(
            path: .replayKit,
            usesOriginalAudio: true,
            echoCancellationEnabled: true)
        #expect(value.supportsOriginalToggle)
        #expect(value.supportsEchoCancellationToggle)
        #expect(!value.supportsDSP)
        #expect(!value.supportsDSPControls)
        #expect(value.echoEngine == .haishinKitMixer)
    }

    @Test func replayKitDSPEnablesDSPControlsAndReplyKitEcho() {
        let value = AudioProcessingCapabilities.resolve(
            path: .replayKit,
            usesOriginalAudio: false,
            echoCancellationEnabled: true)
        #expect(value.supportsOriginalToggle)
        #expect(value.supportsEchoCancellationToggle)
        #expect(value.supportsDSP)
        #expect(value.supportsDSPControls)
        #expect(value.echoEngine == .replayKitDSP)
    }
}
