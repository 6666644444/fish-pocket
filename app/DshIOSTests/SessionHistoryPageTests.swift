import XCTest
@testable import DshIOS

final class SessionHistoryPageTests: XCTestCase {
    private func userRecord(_ seq: Int, _ text: String) -> JSON {
        ["event": ["type": "user/message", "seq": .number(Double(seq)), "data": [
            "source": ["kind": "user"], "content": [["type": "text", "text": .string(text)]],
        ]]]
    }

    @MainActor
    func testLatePageDoesNotJoinAReplacementSnapshotWithTheSameCursor() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "history-fixture", app: app)
        func snapshot(_ text: String) -> JSON {
            ["type": "snapshot", "cursor": 42, "hasMore": true, "records": .array([userRecord(20, text)])]
        }
        let address: JSON = ["kind": "subagent", "parentSessionId": "parent-fixture", "childId": "history-fixture"]
        model.subagentAddress = address
        model.apply(snapshot("original"))
        var stalePrependCount = 0
        await model.loadOlder(beforePrepending: { stalePrependCount += 1 }) { args in
            XCTAssertEqual(args["request"]["address"], address)
            XCTAssertEqual(args["request"]["throughSeq"].int, 42)
            XCTAssertEqual(args["request"]["beforeSeq"].int, 20)
            await Task.yield()
            model.apply(snapshot("replacement"))
            return ["cursor": 42, "hasMore": false, "records": .array([self.userRecord(19, "stale")])]
        }
        XCTAssertEqual(stalePrependCount, 0)
        XCTAssertEqual(model.items.count, 1)
        XCTAssertTrue(model.hasMoreHistory)
        XCTAssertFalse(model.loadingOlder)

        var acceptedPrependCount = 0
        await model.loadOlder(beforePrepending: { acceptedPrependCount += 1 }) { _ in
            ["cursor": 42, "hasMore": false, "records": .array([self.userRecord(19, "valid")])]
        }
        XCTAssertEqual(acceptedPrependCount, 1)
        XCTAssertEqual(model.items.compactMap { item -> String? in
            if case .user(_, let text, _, _) = item { return text }
            return nil
        }, ["valid", "replacement"])
        XCTAssertFalse(model.hasMoreHistory)
    }

    @MainActor
    func testPinnedHistoryJoinsOnceWhileNewEventsAdvanceTheLiveCursor() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "history-fixture", app: app)
        model.apply(["type": "snapshot", "cursor": 42, "hasMore": true,
                     "records": .array([userRecord(20, "existing")])])
        var prepends = 0
        await model.loadOlder(beforePrepending: { prepends += 1 }) { args in
            XCTAssertEqual(args["request"]["throughSeq"].int, 42)
            model.apply(["type": "event", "event": self.userRecord(43, "live")["event"]])
            await model.loadOlder { _ in
                XCTFail("A second scroll trigger must not fetch the same page while it is pending")
                return self.reply([])
            }
            return ["cursor": 42, "hasMore": true, "records": .array([self.userRecord(19, "older")])]
        }
        await model.loadOlder(beforePrepending: { prepends += 1 }) { args in
            XCTAssertEqual(args["request"]["throughSeq"].int, 43)
            XCTAssertEqual(args["request"]["beforeSeq"].int, 19)
            return self.reply([], cursor: 43)
        }

        XCTAssertEqual(prepends, 2, "The final empty page still removes the loading row")
        XCTAssertEqual(model.items.compactMap { item -> String? in
            if case .user(_, let text, _, _) = item { return text }
            return nil
        }, ["older", "existing", "live"])
        XCTAssertFalse(model.hasMoreHistory)
        XCTAssertFalse(model.loadingOlder)
    }

    private func reply(_ sequences: [Int], cursor: Int = 42, more: Bool = false) -> JSON {
        ["cursor": .number(Double(cursor)), "hasMore": .bool(more), "records": .array(sequences.map {
            ["event": ["type": "tool/result", "seq": .number(Double($0))]]
        })]
    }

    func testPinnedCutAndChronologicalRecords() {
        let page = SessionHistoryPage(reply([3, 8, 19], more: true), before: 20, through: 42)
        XCTAssertEqual(page?.events.map { $0["seq"].int ?? -1 }, [3, 8, 19])
        XCTAssertEqual(page?.hasMore, true)
        XCTAssertNil(SessionHistoryPage(reply([19], cursor: 43), before: 20, through: 42))
    }

    func testMalformedPagesCannotAdvanceOrMarkHistoryExhausted() {
        for invalid in [[8, 8], [9, 8], [8, 20], [-1, 19]] {
            XCTAssertNil(SessionHistoryPage(reply(invalid), before: 20, through: 42))
        }
        XCTAssertNil(SessionHistoryPage(reply([], more: true), before: 20, through: 42))
        XCTAssertEqual(SessionHistoryPage(reply([]), before: 0, through: 42)?.hasMore, false)
    }
}
