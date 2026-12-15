import XCTest
@testable import DshIOS

final class QueuedMessageTests: XCTestCase {
    @MainActor
    func testOnlyPendingUserTextCanBeEditedWithoutChangingItsLaneOrIdentity() throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "queue-fixture", app: app)
        func item(_ id: String?, kind: String = "user", attachment: Bool = false) -> JSON {
            var content: [JSON] = [["type": "text", "text": "before"]]
            if attachment { content.append(["type": "image"]) }
            var fields: [String: JSON] = ["source": ["kind": .string(kind), "rpcId": "local-echo"], "content": .array(content)]
            if let id { fields["id"] = .string(id) }
            return .object(fields)
        }
        model.apply(["type": "snapshot", "cursor": 1, "projections": ["values": ["inbox": [
            "next-turn": .array([item("queued"), item("image", attachment: true), item("host", kind: "note"), item(nil)]),
            "next-step": .array([item("steered"), item("step-context", kind: "note")])
        ]]]])

        let rows = model.composer.queueRows
        XCTAssertEqual(rows.map(\.id), ["queued", "image", "host"])
        XCTAssertEqual(model.composer.steerRows.map(\.id), ["steered"])
        let queued = try XCTUnwrap(rows.first)
        XCTAssertEqual(queued.requestId, "local-echo")
        XCTAssertEqual(queued.observation(throughSeq: 6), [
            "lane": "next-turn", "kind": "user", "requestId": "local-echo", "throughSeq": 6,
            "content": [["type": "text", "text": "before"]],
        ])
        XCTAssertEqual(queued.editAction(" first\nsecond "), ["kind": "edit-if-current", "expectedLane": "next-turn",
                                                               "expectedText": ["before"], "content": [["type": "text", "text": " first\nsecond "]]])
        XCTAssertNil(queued.editAction("\n "))
        XCTAssertNil(queued.editAction("before"))
        XCTAssertNil(rows.first { $0.id == "image" }?.editAction("must keep the image"))
        XCTAssertNil(rows.first { $0.id == "host" }?.editAction("not the user's message"))
        XCTAssertEqual(model.composer.steerRows.first?.editAction("new")?["expectedLane"], "next-step")
    }

    @MainActor
    func testChangedAttachmentWithSamePreviewIsNotTheDisplayedQueueRow() throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "queue-fixture", app: app)
        func row(_ id: String) throws -> QueueRow {
            let item: JSON = ["id": "same-item", "source": ["kind": "user"], "content": [
                ["type": "file", "attachment": ["name": "same.txt", "id": .string(id)]],
            ]]
            model.apply(["type": "snapshot", "cursor": 1, "projections": ["values": [
                "inbox": ["next-turn": .array([item])],
            ]]])
            return try XCTUnwrap(model.composer.queueRows.first)
        }
        let before = try row("before")
        let after = try row("after")
        XCTAssertEqual(before.attachments, after.attachments)
        XCTAssertNotEqual(before, after)
        XCTAssertNotEqual(before.observation(), after.observation())
        XCTAssertTrue(before.observation()["requestId"].isNull)
        XCTAssertNil(before.observation()["throughSeq"].int)
    }

    @MainActor
    func testReconnectRetainsOnlyAProvenUnbrokenTurn() throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "call-reconnect", app: app)
        let start: JSON = ["event": ["seq": 5, "type": "turn/start", "data": ["turn": 1]]]
        let step: JSON = ["event": ["seq": 6, "type": "step/start", "data": ["turn": 1, "step": 1]]]
        model.apply(["type": "snapshot", "cursor": 5, "records": [start]])
        model.apply(["type": "snapshot", "cursor": 6, "records": [start, step]])
        XCTAssertEqual(model.observedTurn, 5)
        model.apply(["type": "snapshot", "cursor": 8, "records": [start, step,
            ["event": ["seq": 7, "type": "turn/end", "data": ["turn": 1, "reason": ["kind": "completed"]]]],
            ["event": ["seq": 8, "type": "turn/start", "data": ["turn": 2]]],
        ]])
        XCTAssertEqual(model.observedTurn, 8)
        model.apply(["type": "snapshot", "cursor": 12, "records": [
            ["event": ["seq": 11, "type": "turn/start", "data": ["turn": 3]]],
            ["event": ["seq": 12, "type": "step/start", "data": ["turn": 3, "step": 1]]],
        ]])
        XCTAssertEqual(model.observedTurn, 12)
    }

    @MainActor
    func testTurnObservationIsStableAcrossStepsButNotAcrossTurns() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "turn-fixture", app: app)
        model.apply(["type": "snapshot", "cursor": 6, "records": [
            ["event": ["seq": 1, "type": "turn/start", "data": ["turn": 1]]],
            ["event": ["seq": 6, "type": "step/start", "data": ["turn": 1, "step": 2]]],
        ]])
        let first = try XCTUnwrap(model.observedTurn)
        XCTAssertEqual(first, 6)
        model.apply(["type": "event", "event": ["seq": 7, "type": "step/start", "data": ["turn": 1, "step": 3]]])
        XCTAssertEqual(model.observedTurn, first)
        model.apply(["type": "event", "event": ["seq": 8, "type": "turn/end", "data": ["turn": 1, "reason": ["kind": "completed"]]]])
        XCTAssertNil(model.observedTurn)
        model.apply(["type": "event", "event": ["seq": 9, "type": "turn/start", "data": ["turn": 2]]])
        await model.cancel(observed: first)
        await model.continueGeneration(after: 8)
        XCTAssertEqual(model.observedTurn, 9)
        XCTAssertTrue(model.running)
        XCTAssertNil(model.error)
    }
}
