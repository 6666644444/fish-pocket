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
        XCTAssertEqual(queued.editAction(" first\nsecond "), ["kind": "edit-if-current", "expectedLane": "next-turn",
                                                               "expectedText": ["before"], "content": [["type": "text", "text": " first\nsecond "]]])
        XCTAssertNil(queued.editAction("\n "))
        XCTAssertNil(queued.editAction("before"))
        XCTAssertNil(rows.first { $0.id == "image" }?.editAction("must keep the image"))
        XCTAssertNil(rows.first { $0.id == "host" }?.editAction("not the user's message"))
        XCTAssertEqual(model.composer.steerRows.first?.editAction("new")?["expectedLane"], "next-step")
    }
}
