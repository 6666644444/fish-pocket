import XCTest
@testable import DshIOS

final class StreamRecoveryTests: XCTestCase {
    func testPairedCardIntervalsDoNotCombineClocksOrFailedAttempts() throws {
        let source = #"""
        {"turnMs":180000,"modelMs":172000,"toolMs":3000,"attempts":4,"repeated":1,"failed":1,
         "batches":2,"toolsRequested":3,"firstOutputMs":16000,"requestStartMs":10,"firstOutputWaitMs":500,
         "viewStreamMs":20000,"viewCallMs":24000,"viewCalls":2,"viewsAccepted":1,
         "acceptedViewStreamMs":80000,"acceptedViewLastDeltaMs":157000,"acceptedViewCallMs":160000,"viewReceiptMs":161000}
        """#
        var timing = try JSONDecoder().decode(FishTurnTiming.self, from: Data(source.utf8))
        let phases = timing.phases
        XCTAssertEqual(phases.outputWait, 500)
        XCTAssertEqual(phases.streaming, 77_000)
        XCTAssertEqual(phases.dispatchWait, 3_000)
        XCTAssertEqual(phases.receiptWait, 1_000)
        XCTAssertEqual(phases.remaining, 19_000)
        XCTAssertNil(phases.inlineRecorded)
        timing.viewsAccepted = 2
        XCTAssertNil(timing.phases.remaining)
        timing.acceptedViewStreamMs = nil
        XCTAssertNil(timing.phases.streaming)
        timing.firstOutputWaitMs = nil
        XCTAssertNil(timing.phases.outputWait)
        timing.firstOutputWaitMs = 180_001
        XCTAssertNil(timing.phases.outputWait)
        timing.viewReceiptMs = -1
        XCTAssertNil(timing.phases.receiptWait)
        timing.acceptedViewLastDeltaMs = .max
        XCTAssertNil(timing.phases.dispatchWait)
    }

    func testOversizeAndSuccessfulCallsShowIndependentWaitsAndRejectBadOffsets() {
        var sample = FishTurnTiming(turnMs: 90_000, modelMs: 80_000, toolMs: 2_000, attempts: 4,
                                    repeated: 0, failed: 0, batches: 3, toolsRequested: 5,
                                    inputTokens: nil, outputTokens: nil)
        sample.viewOverLimit = 1
        sample.limitedViewRequestMs = 2_000
        sample.limitedViewReasoningMs = 32_000
        sample.limitedViewStreamMs = 38_000
        sample.limitedViewLastDeltaMs = 42_000
        sample.limitedViewResultMs = 43_000
        sample.callsAfterLimit = 3
        XCTAssertEqual(sample.phases.limitAt, 43_000)
        XCTAssertEqual(sample.phases.limitReasoning, 32_000)
        XCTAssertEqual(sample.phases.limitStreaming, 4_000)
        XCTAssertEqual(sample.phases.afterLimit, 47_000)
        XCTAssertEqual(sample.phases.laterCalls, 3)
        XCTAssertNil(sample.phases.streaming)
        XCTAssertNil(sample.phases.reasoning)
        sample.viewsAccepted = 1
        sample.acceptedViewRequestMs = 60_000
        sample.acceptedViewReasoningMs = 7_000
        sample.acceptedViewStreamMs = 68_000
        sample.acceptedViewLastDeltaMs = 77_000
        sample.acceptedViewCallMs = 77_300
        sample.viewReceiptMs = 78_000
        XCTAssertEqual(sample.phases.beforeCardRequest, 60_000)
        XCTAssertEqual(sample.phases.reasoning, 7_000)
        XCTAssertEqual(sample.phases.remaining, 12_000)
        XCTAssertEqual(sample.phases.afterLimit, 47_000)
        sample.limitedViewLastDeltaMs = 50_000
        sample.limitedViewReasoningMs = .max
        sample.acceptedViewReasoningMs = 9_000
        sample.callsAfterLimit = -1
        XCTAssertNil(sample.phases.reasoning)
        XCTAssertNil(sample.phases.limitReasoning)
        XCTAssertNil(sample.phases.limitStreaming)
        XCTAssertNil(sample.phases.laterCalls)
        sample.viewOverLimit = 0
        XCTAssertNil(sample.phases.limitAt)
        sample.limitedViewResultMs = .min
        sample.viewOverLimit = 1
        XCTAssertNil(sample.phases.afterLimit)
    }

    func testLegacyAndInlineTimingAreConservative() throws {
        var timing = FishTurnTiming(turnMs: 222, modelMs: 200, toolMs: 0, attempts: 1,
                                    repeated: 0, failed: 0, batches: 0, toolsRequested: 0,
                                    inputTokens: nil, outputTokens: nil)
        timing.requestStartMs = 10
        timing.firstOutputMs = 20
        timing.inlineMarkerMs = 212
        timing.firstTextMs = 45
        XCTAssertEqual(timing.phases.outputWait, 10)
        XCTAssertEqual(timing.phases.inlineRecorded, 167)
        XCTAssertNil(timing.phases.streaming)
        timing.inlineMarkerMs = .min
        timing.requestStartMs = -1
        XCTAssertNil(timing.phases.inlineRecorded)
        XCTAssertNil(timing.phases.outputWait)
        timing.acceptedViewStreamMs = 100
        timing.acceptedViewLastDeltaMs = 90
        timing.acceptedViewCallMs = 110
        timing.viewReceiptMs = 109
        timing.viewsAccepted = 1
        XCTAssertNil(timing.phases.streaming)
        XCTAssertNil(timing.phases.receiptWait)
        XCTAssertNil(timing.phases.remaining)
    }

    private let snapshot: JSON = [
        "revision": 14, "activeAttempt": [
            "attemptId": "one", "turn": 9, "step": 2, "startedAfterSeq": 41, "nextIndex": 6,
            "stream": [
                ["type": "reasoning-chunks", "index": 0, "texts": ["a", "b"]],
                ["type": "text-chunks", "index": 1, "texts": ["你", "好"]],
                ["type": "tool-call-chunks", "index": 2, "id": "call", "name": "show_view", "args": ["prefix", "card"]]
            ]
        ]
    ]

    func testReconnectContinuesOnceAndNeverReplaysSpeech() throws {
        var live = StreamRecovery()
        XCTAssertTrue(live.restore(snapshot, cursor: 41, privateChat: true))
        XCTAssertEqual(live.turn, 9)
        XCTAssertEqual(live.step, 2)
        XCTAssertEqual(live.partials[0]?.text, "ab")
        XCTAssertEqual(live.partials[1]?.text, "你好")
        XCTAssertEqual(live.partials[2]?.toolId, "call")
        XCTAssertEqual(live.partials[2]?.text, "")
        XCTAssertEqual(live.partials[2]?.cardPending, true)
        let next: JSON = ["type": "chunk", "index": 6, "attemptId": "one", "revision": 15,
                          "chunk": ["type": "text-delta", "index": 1, "text": "!"]]
        XCTAssertEqual(live.accept(next, privateChat: true), .text("!"))
        XCTAssertEqual(live.accept(next, privateChat: true), .none)
        XCTAssertEqual(live.partials[1]?.text, "你好!")
        XCTAssertEqual(live.accept(["type": "end", "attemptId": "other"], privateChat: true), .none)
        XCTAssertNotNil(live.id)
        XCTAssertEqual(live.accept(["type": "end", "attemptId": "one", "index": 7], privateChat: true), .end)
        XCTAssertNil(live.id)
        XCTAssertNil(live.turn)
        XCTAssertTrue(live.partials.isEmpty)
        XCTAssertEqual(live.accept(next, privateChat: true), .none)
    }

    func testReplacementIsAuthoritativeGapDropsTransientAndNewAttemptRecovers() throws {
        var live = StreamRecovery()
        XCTAssertTrue(live.restore(snapshot, cursor: 41, privateChat: false))
        XCTAssertTrue(live.restore(snapshot, cursor: 41, privateChat: false))
        XCTAssertEqual(live.partials[2]?.text, "prefixcard")
        XCTAssertEqual(live.accept(["type": "chunk", "attemptId": "one", "index": 8, "chunk": ["type": "text-delta", "index": 1, "text": "lost"]], privateChat: false), .end)
        XCTAssertTrue(live.partials.isEmpty)
        XCTAssertEqual(live.accept(["type": "start", "attemptId": "two", "turn": 10, "step": 1, "revision": 1], privateChat: false), .start)
        XCTAssertEqual(live.accept(["type": "chunk", "index": 0, "attemptId": "two", "chunk": ["type": "text-delta", "text": "new", "index": 0]], privateChat: false), .text("new"))
        XCTAssertEqual(live.partials[0]?.text, "new")
        XCTAssertFalse(live.restore(snapshot, cursor: 40, privateChat: true))
        XCTAssertNil(live.id)
        XCTAssertFalse(live.restore(.null, cursor: 100, privateChat: true))
        XCTAssertEqual(live.accept(["type": "chunk", "chunk": ["type": "text-delta", "text": "bad"]], privateChat: false), .none)
        XCTAssertTrue(live.partials.isEmpty)
    }

    func testCompactPrefixHandlesRawChunksAndRejectsBadCounts() throws {
        var live = StreamRecovery()
        let raw: JSON = ["activeAttempt": ["attemptId": "a", "nextIndex": 2, "stream": [
            ["type": "chunk", "chunk": ["type": "text-delta", "index": 0, "text": "x"]],
            ["type": "text-chunks", "index": 0, "texts": ["y"]]
        ]]]
        XCTAssertTrue(live.restore(raw, cursor: 5, privateChat: false))
        XCTAssertEqual(live.partials[0]?.text, "xy")
        XCTAssertFalse(live.restore(["activeAttempt": ["attemptId": "a", "nextIndex": 3, "stream": raw["activeAttempt"]["stream"]]], cursor: 5, privateChat: false))
        XCTAssertTrue(live.partials.isEmpty)
        XCTAssertFalse(live.restore(["activeAttempt": ["attemptId": "a", "nextIndex": 1, "stream": [["type": "text-chunks", "index": -1, "texts": ["bad"]]]]], cursor: 5, privateChat: false))
    }

    func testToolDecodeWaitsForCloseAndCachesOnlyUntilNextChunk() throws {
        var partial = StreamRecovery.Partial(kind: "tool")
        XCTAssertTrue(partial.appendTool(["name": "read", "argumentsDelta": "{\"path\":\""], privateChat: false))
        for _ in 0..<1_024 {
            XCTAssertTrue(partial.appendTool(["argumentsDelta": "界"], privateChat: false))
            XCTAssertNil(partial.decodable)
        }
        XCTAssertTrue(partial.appendTool(["argumentsDelta": "\"}\n "], privateChat: false))
        XCTAssertNotNil(partial.decodable)
        partial.decodeIfNeeded()
        XCTAssertEqual(partial.arguments["path"].string?.count, 1_024)
        XCTAssertNil(partial.decodable)
        XCTAssertTrue(partial.appendTool(["argumentsDelta": "incomplete"], privateChat: false))
        XCTAssertTrue(partial.arguments.isNull)
        XCTAssertNil(partial.decodable)
    }

    func testPrivateShowViewNeverDecodesOrPublishesStreamingMarkup() throws {
        var live = StreamRecovery()
        XCTAssertTrue(live.restore(snapshot, cursor: 41, privateChat: true))
        for i in 6..<2_006 {
            let delta: JSON = ["type": "chunk", "attemptId": "one", "index": .number(Double(i)),
                               "chunk": ["type": "tool-call-delta", "index": 2, "argumentsDelta": "large partial HTML"]]
            XCTAssertEqual(live.accept(delta, privateChat: true), .none)
        }
        XCTAssertEqual(live.partials[2]?.text, "")
        XCTAssertEqual(live.partials[2]?.toolName, "show_view")
    }
}
