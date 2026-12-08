import CoreGraphics
import Testing
@testable import liveAPP

struct ReplayVideoConfigurationGateTests {
    @Test("設定完成前阻擋影格且只允許一個設定工作")
    func firstFrameWaitsForConfiguration() throws {
        let gate = ReplayVideoConfigurationGate()
        #expect(!gate.isReady)
        let token = try #require(gate.begin())
        #expect(gate.begin() == nil)
        #expect(!gate.isReady)
        gate.finish(token, succeeded: true)
        #expect(gate.isReady)
        #expect(gate.begin() == nil)
    }

    @Test("舊世代完成與設定失敗都不能開放新串流")
    func staleAndFailedConfigurationStayClosed() throws {
        let gate = ReplayVideoConfigurationGate()
        let old = try #require(gate.begin())
        gate.reset()
        let current = try #require(gate.begin())
        gate.finish(old, succeeded: true)
        #expect(!gate.isReady)
        #expect(gate.begin() == nil)
        gate.finish(current, succeeded: false)
        #expect(!gate.isReady)
    }

    @Test("ReplayKit 自動尺寸以原始來源旋轉一次，不沿用 854×480",
          arguments: [CaptureStreamRotation.none, .left, .right])
    func nativeSizeUsesRawSource(_ rotation: CaptureStreamRotation) {
        let geometry = CaptureStreamGeometry.resolve(
            output: .zero, intermediate: .zero,
            source: CGSize(width: 1334, height: 1920), rotation: rotation,
            fixedCanvas: nil, fallback: CGSize(width: 854, height: 480))
        #expect(geometry.encoderSize == (rotation.swapsDimensions
            ? CGSize(width: 1920, height: 1334) : CGSize(width: 1334, height: 1920)))
    }
}
