import Foundation
import Testing
@testable import liveAPP

struct JSONDepthTests {
    @Test func measuresObjectsAndArrays() {
        #expect(JSONDepth.maxDepth(Data(#"{"a":[{"b":[1]}],"c":2}"#.utf8)) == 4)
    }

    @Test func ignoresBracesInStrings() {
        #expect(JSONDepth.maxDepth(Data(#"{"text":"{not structure} \"[]\"","n":1}"#.utf8)) == 1)
    }

    @Test func rejectsMalformedOrUnbalancedJSON() {
        #expect(JSONDepth.maxDepth(Data(#"{"a":1"#.utf8)) == nil)
        #expect(JSONDepth.maxDepth(Data(#"{"a":"unterminated}"#.utf8)) == nil)
        #expect(JSONDepth.maxDepth(Data(#"{"a":1}}"#.utf8)) == nil)
    }

    @Test func isSafeUsesRequestedLimit() {
        let data = Data(#"{"a":[{"b":1}]}"#.utf8)
        #expect(JSONDepth.isSafe(data, maxDepth: 4))
        #expect(!JSONDepth.isSafe(data, maxDepth: 3))
        #expect(!JSONDepth.isSafe(Data(#"{"a":"unterminated}"#.utf8), maxDepth: 32))
    }
}
