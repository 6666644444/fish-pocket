import XCTest
@testable import DshIOS

final class SessionStreamResumeTests: XCTestCase {
    @MainActor
    func testReentryUsesTheSnapshotOnceWithoutReplayingAudioOrRetiredFrames() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let chat = SessionModel(sessionId: "stream-fixture", app: app)
        defer { chat.stop(); app.retire() }
        var heard = [String]()
        chat.callListener = { if case .text(let text) = $0 { heard.append(text) } }
        let snapshot: JSON = [
            "type": "snapshot", "cursor": 42, "records": [],
            "assistantStream": ["revision": 12, "activeAttempt": [
                "attemptId": "current", "turn": 2, "step": 1, "startedAfterSeq": 42, "nextIndex": 3,
                "stream": [["type": "text-chunks", "index": 0, "texts": ["a", "b", "c"]]]
            ]]
        ]
        let suffix: JSON = ["type": "assistant-stream", "frame": [
            "type": "chunk", "attemptId": "current", "revision": 13, "index": 3,
            "chunk": ["type": "text-delta", "index": 0, "text": "d"]
        ]]
        chat.apply(snapshot)
        chat.apply(snapshot)
        XCTAssertTrue(chat.running)
        XCTAssertEqual(chat.liveTurn, 2)
        XCTAssertTrue(heard.isEmpty)
        guard case .text(_, let initial)? = chat.live.first else { return XCTFail("Missing baseline text") }
        XCTAssertEqual(initial, "abc")
        chat.apply(suffix)
        chat.apply(suffix)
        XCTAssertEqual(heard, ["d"])
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .text(_, let text)? = chat.live.first, text == "abcd" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .text(_, let joined)? = chat.live.first else { return XCTFail("Lost prefix") }
        XCTAssertEqual(joined, "abcd")
        chat.apply(["type": "snapshot", "records": [], "cursor": 45])
        XCTAssertTrue(chat.live.isEmpty)
        XCTAssertNil(chat.liveTurn)
        chat.apply(suffix)
        XCTAssertEqual(heard, ["d"])
        app.retire()
        chat.apply(snapshot)
        chat.apply(suffix)
        XCTAssertTrue(chat.live.isEmpty)
        XCTAssertEqual(heard, ["d"])
    }

    @MainActor
    func testStopCancelsQueuedProjectionAndPublishBeforeSwitchingOwners() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        defer { app.retire() }
        let chat = SessionModel(sessionId: "switch-fixture", app: app)
        chat.apply(["type": "assistant-stream", "frame": [
            "type": "start", "attemptId": "old", "turn": 1, "revision": 1
        ]])
        chat.apply(["type": "assistant-stream", "frame": [
            "type": "chunk", "attemptId": "old", "revision": 2, "index": 0,
            "chunk": ["type": "text-delta", "index": 0, "text": "old"]
        ]])
        chat.stop()
        chat.apply(["type": "snapshot", "cursor": 2, "records": []])
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertFalse(chat.running)
        XCTAssertTrue(chat.live.isEmpty)
        XCTAssertNil(chat.liveTurn)
    }
}
