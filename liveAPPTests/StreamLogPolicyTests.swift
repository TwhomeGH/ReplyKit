import Testing
import RTMPHaishinKit
@testable import liveAPP

@Suite("串流日誌共用政策")
struct StreamLogPolicyTests {
    @Test("關閉詳細日誌仍保留必要摘要、警告與錯誤")
    func essentialEventsSurviveDetailedToggle() {
        #expect(StreamLogPolicy.transport(.info, always: true, detailed: false))
        #expect(StreamLogPolicy.transport(.warn, always: false, detailed: false))
        #expect(StreamLogPolicy.transport(.error, always: false, detailed: false))
        #expect(!StreamLogPolicy.transport(.debug, always: false, detailed: false))
        #expect(StreamLogPolicy.transport(.debug, always: false, detailed: true))
        #expect(!StreamLogPolicy.transport(.trace, always: false, detailed: true))
        #expect(!StreamLogPolicy.transport(.info, always: false, detailed: true,
            message: "VideoCodec: [60FPS Debug] pending frames = 1"))
        #expect(!StreamLogPolicy.transport(.debug, always: false, detailed: true,
            message: "video sequence header queued size=40"))
        #expect(StreamLogPolicy.transport(.warn, always: true, detailed: false,
            message: "[60FPS Debug] pending frames = 1"))
    }

    @Test("核心摘要相容規則不放行逐幀文字")
    func coreSummaryCompatibility() {
        #expect(StreamLogPolicy.core("[AudioWorkAudit] pending=1"))
        #expect(StreamLogPolicy.core("[ContentSyncAudit] paired=2"))
        #expect(!StreamLogPolicy.core("frame=42"))
    }

    @Test("秘密與網址遮蔽、單筆長度有界")
    func sanitizesSecrets() {
        let result = StreamLogPolicy.sanitize("publish myStreamSecret rtmp://host/live password=abc", secrets: ["myStreamSecret"])
        #expect(!result.contains("myStreamSecret"))
        #expect(!result.contains("rtmp://"))
        #expect(!result.contains("abc"))
        #expect(StreamLogPolicy.sanitize(String(repeating: "x", count: 5000)).count == 4096)
    }
}
