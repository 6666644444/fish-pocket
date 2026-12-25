import XCTest
@testable import DshIOS

final class FishTurnTimingTests: XCTestCase {
    @MainActor
    func testPrivateCardStreamOnlyPublishesIdentityChanges() {
        var card = SessionModel.LivePartial(kind: "tool")
        XCTAssertTrue(card.appendTool(["argumentsDelta": "prefix"], privateChat: true))
        XCTAssertTrue(card.appendTool(["name": "show_view", "argumentsDelta": "markup"], privateChat: true))
        XCTAssertTrue(card.cardPending)
        XCTAssertTrue(card.text.isEmpty)
        XCTAssertTrue(card.appendTool(["id": "first"], privateChat: true))
        for _ in 0..<512 {
            XCTAssertFalse(card.appendTool(["id": "first", "argumentsDelta": "多字节卡片🎛"], privateChat: true))
        }
        XCTAssertEqual(card.toolId, "first")
        XCTAssertEqual(card.toolName, "show_view")
        XCTAssertTrue(card.text.isEmpty)
        for (name, own) in [("show_view", false), ("mcp__server__show_view", true), ("write_file", true)] {
            var other = SessionModel.LivePartial(kind: "tool")
            XCTAssertTrue(other.appendTool(["name": .string(name), "argumentsDelta": "a"], privateChat: own))
            XCTAssertTrue(other.appendTool(["argumentsDelta": "b"], privateChat: own))
            XCTAssertFalse(other.cardPending)
            XCTAssertEqual(other.text, "ab")
        }
    }

    @MainActor
    func testCardClockSeparatesTurnsAndDropsStaleOrRevokedCallbacks() throws {
        var time = 1.0
        let clock = FishCardClock(now: { time })
        let match = "9UmaC/FW2YSvWFuSSrN3oxlcQnv6yI8qCnXR3uEJOAc="
        XCTAssertNil(clock.start(session: "bot", turn: 42))
        clock.configure(window: "window")
        let live = try XCTUnwrap(clock.start(session: "bot", turn: 42))
        XCTAssertNil(clock.witness(session: "other", turn: 42))
        XCTAssertNil(clock.witness(session: "bot", turn: 41))
        let view = try XCTUnwrap(clock.witness(session: "bot", turn: 42))
        time = 1.03
        live(.text)
        time = 1.05
        live(.text)
        XCTAssertNil(clock.sample(matching: match))
        time = 1.12
        view(.mounted)
        time = 1.20
        view(.webLoaded)
        XCTAssertNil(clock.sample(matching: "another"))
        let sample = try XCTUnwrap(clock.sample(matching: match))
        XCTAssertEqual(sample.nativeTextMs, 30)
        XCTAssertEqual(sample.nativeMountMs, 120)
        XCTAssertEqual(sample.webLoadMs, 200)
        clock.stopWatching()
        clock.configure(window: "window")
        XCTAssertEqual(clock.sample(matching: match), sample)
        _ = clock.start(session: "bot", turn: 43)
        view(.mounted)
        XCTAssertNil(clock.sample(matching: match))
        _ = clock.start(session: "bot", turn: 42)
        view(.mounted)
        XCTAssertNil(clock.sample(matching: match))
        let current = try XCTUnwrap(clock.witness(session: "bot", turn: 42))
        clock.stopWatching()
        current(.mounted)
        XCTAssertNil(clock.sample(matching: match))
        let last = try XCTUnwrap(clock.start(session: "bot", turn: 42))
        last(.mounted)
        clock.configure(window: nil)
        last(.webLoaded)
        XCTAssertNil(clock.sample(matching: match))
    }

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
         "requestStartMs":2,"firstOutputMs":25,"firstToolMs":80,"viewStreamMs":100,"viewCallMs":8000,
         "viewReceiptMs":8100,"firstTextMs":9500,"viewCalls":3,"viewOverLimit":1,"viewsAccepted":2,"displayMatch":"private-id","displayWindow":"private-key",
         "model":"private-model","session":"private-session","prompt":"private-content","error":"private-relay"}
        """#
        let sample = try JSONDecoder().decode(FishTurnTiming.self, from: Data(source.utf8))
        let report = try XCTUnwrap(sample.report)
        XCTAssertFalse(report.contains("private-"))
        XCTAssertFalse(report.contains("inputTokens"))
        XCTAssertFalse(report.contains("outputTokens"))
        XCTAssertTrue(report.contains(#""repeated":1"#))
        XCTAssertTrue(report.contains(#""viewReceiptMs":8100"#))
        XCTAssertTrue(report.contains(#""viewsAccepted":2"#))
        XCTAssertTrue(report.contains(#""viewOverLimit":1"#))
        XCTAssertTrue(report.contains(#""firstTextMs":9500"#))
        XCTAssertTrue(report.contains(#""viewStreamMs":100"#))
    }
}
