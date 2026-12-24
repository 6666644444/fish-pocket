import XCTest
@testable import DshIOS

final class FishTurnTimingTests: XCTestCase {
    @MainActor
    func testOnlyReportsADominantPhaseWhenSupported() throws {
        func sample(_ model: Int, _ tools: Int, _ total: Int = 180_000) -> FishTurnTiming {
            FishTurnTiming(turnMs: total, modelMs: model, toolMs: tools, attempts: 4, repeated: 1,
                           failed: 1, batches: 2, toolsRequested: 3,
                           inputTokens: 42, outputTokens: nil)
        }
        XCTAssertEqual(sample(150_000, 18_000).dominant, .model)
        XCTAssertEqual(sample(30_000, 140_000).dominant, .tools)
        XCTAssertEqual(sample(80_000, 76_000).dominant, .unknown)
        XCTAssertEqual(sample(0, 0, 0).dominant, .unknown)
        XCTAssertEqual(sample(200_000, 1).dominant, .unknown)
        XCTAssertEqual(sample(130_000, 140_000).dominant, .unknown)
    }

    @MainActor
    func testReportOnlyContainsTypedCountersAndDropsUnreportedTotals() throws {
        let source = #"""
        {"turnMs":180000,"modelMs":160000,"toolMs":15000,"attempts":4,"repeated":1,"failed":1,
         "batches":2,"toolsRequested":4,"inputTokens":null,"outputTokens":null,
         "model":"private-model","session":"private-session","prompt":"private-content","error":"private-relay"}
        """#
        let sample = try JSONDecoder().decode(FishTurnTiming.self, from: Data(source.utf8))
        let report = try XCTUnwrap(sample.report)
        XCTAssertFalse(report.contains("private-"))
        XCTAssertFalse(report.contains("inputTokens"))
        XCTAssertFalse(report.contains("outputTokens"))
        XCTAssertTrue(report.contains(#""repeated":1"#))
    }
}
