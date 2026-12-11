import Foundation
import Testing
@testable import liveAPP

struct MetricReportJSONTests {
    @Test func measuresNestedObjectsAndArrays() {
        let data = Data(#"{"a":[{"b":[1]}],"c":2}"#.utf8)
        #expect(MetricReportJSON.maxDepth(data) == 4)
    }

    @Test func ignoresBracesInsideStringsAndEscapes() {
        let data = Data(#"{"text":"{not structure} \"[]\"","n":1}"#.utf8)
        #expect(MetricReportJSON.maxDepth(data) == 1)
    }

    @Test func malformedJSONReturnsNil() {
        #expect(MetricReportJSON.maxDepth(Data(#"{"a":1"#.utf8)) == nil)
        #expect(MetricReportJSON.maxDepth(Data(#"{"a":"unterminated}"#.utf8)) == nil)
        #expect(MetricReportJSON.maxDepth(Data(#"{"a":1}}"#.utf8)) == nil)
    }

    @Test func deepReportIsNotParsedByAnalysis() {
        var text = #"{"diskSpaceUsageMetrics":{"totalDiskSpaceCapacity":"10 GB"}}"#
        // 建立超過安全深度的巢狀陣列，確認分析會明確拒絕而不是嘗試解析。
        let deep = String(repeating: "[", count: MetricReportJSON.maxSafeDepth + 1)
            + "0"
            + String(repeating: "]", count: MetricReportJSON.maxSafeDepth + 1)
        text = "{\"schemaVersion\":1,\"report\":{\"diagnosticMetrics\":{\"crashDiagnostics\":" + deep + "}}}"
        #expect(throws: (any Error).self) {
            _ = try MetricReportAnalysis.parse(text)
        }
    }

    @Test func rawMetricKitReportIsSupported() throws {
        let text = #"{"diskSpaceUsageMetrics":{"totalDiskSpaceCapacity":"256000000 kB","totalDiskSpaceUsedSize":"244752658 kB"}}"#
        let result = try MetricReportAnalysis.parse(text)
        let fraction = try #require(result.deviceStorageFraction)
        #expect(abs(fraction - 0.9560650703125) < 0.000001)
    }
}
