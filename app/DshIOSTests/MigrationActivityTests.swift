import XCTest
@testable import DshIOS

final class MigrationActivityTests: XCTestCase {
    private func ask(_ session: String, _ event: String, _ id: String) -> JSON {
        ["type": "waterfall", "event": .string(event), "agentId": .string(session),
         "eventId": .string(id), "request": [:]]
    }

    private func emit(_ event: String, _ args: [JSON]) -> JSON {
        ["type": "emit", "event": .string("api-session/" + event), "args": .array(args)]
    }

    @MainActor
    func testCancelClearsOnlyTheMatchingInteractionAndUnblocksTheLastOne() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        defer { app.retire() }
        await app.handleRemoteEvent(ask("a", "approval/request", "allow"))
        await app.handleRemoteEvent(ask("a", "approval/request", "other"))
        await app.handleRemoteEvent(ask("b", "user-questions/request", "question"))
        XCTAssertFalse(app.idleForMigration)
        for _ in 0..<2 { await app.handleRemoteEvent(["type": "cancel", "eventId": "allow"]) }
        XCTAssertEqual(app.approvals["a"]?.map(\.id), ["other"])
        await app.handleRemoteEvent(["type": "cancel", "eventId": "other"])
        XCTAssertTrue(app.approvals.isEmpty)
        XCTAssertTrue(app.isWaiting("b"))
        XCTAssertFalse(app.idleForMigration)
        await app.handleRemoteEvent(["type": "cancel", "eventId": "question"])
        XCTAssertTrue(app.questionRequests.isEmpty)
        XCTAssertTrue(app.idleForMigration)
    }

    @MainActor
    func testFailedDeliveryLeavesTheApprovalAndQuestionAvailableForRetry() async throws {
        // No ready event: neither reply can reach a host.
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        defer { app.retire() }
        await app.handleRemoteEvent(ask("a", "approval/request", "approve"))
        await app.handleRemoteEvent(ask("a", "user-questions/request", "ask"))
        let approval = try XCTUnwrap(app.approvals["a"]?.first)
        await app.answerApproval(approval, session: "a", allow: false)
        let sent = await app.settleQuestion("ask", session: "a", outcome: ["kind": "next"])
        XCTAssertFalse(sent)
        XCTAssertEqual(app.approvals["a"]?.first, approval)
        XCTAssertEqual(app.questionRequests["a"]?.first?.eventId, "ask")
        XCTAssertFalse(app.idleForMigration)
        await app.handleRemoteEvent(["type": "cancel", "eventId": "ask"])
        XCTAssertFalse(app.idleForMigration)
        await app.handleRemoteEvent(["type": "cancel", "eventId": "approve"])
        XCTAssertTrue(app.idleForMigration)
    }

    @MainActor
    func testPlanRejectionFailureKeepsTheQuestionAndShowsRetryFeedback() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        defer { app.retire() }
        let model = SessionModel(sessionId: "s", app: app)
        await app.handleRemoteEvent([
            "type": "waterfall", "event": "user-questions/request", "agentId": "s", "eventId": "review",
            "request": ["questions": [[
                "id": "p", "question": "Ready?", "detail": "Draft", "options": [["label": "Yes"]],
                "intent": ["kind": "plan-review", "approve": "Yes"]
            ]]]
        ])
        let plan = try XCTUnwrap(model.questions.first)
        let review = try XCTUnwrap(plan.planReview)
        let failure = await model.declineQuestion(plan)
        XCTAssertEqual(failure, String(localized: "当前无法提交，请稍候再试。"))
        XCTAssertEqual(model.questions.map(\.id), ["review"])
        XCTAssertFalse(app.idleForMigration)
        let second = await model.approvePlan(plan, review: review)
        XCTAssertEqual(second, failure)
        await app.handleRemoteEvent(["type": "cancel", "eventId": "review"])
        XCTAssertTrue(model.questions.isEmpty)
        XCTAssertTrue(app.idleForMigration)
    }

    @MainActor
    func testRemovedBeforeOrAfterListingCannotLeaveAStaleRunningFlag() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        defer { app.retire() }
        app.notePlaceholder("known")
        await app.handleRemoteEvent(emit("status", ["known", true]))
        await app.handleRemoteEvent(emit("status", ["unknown", true]))
        XCTAssertFalse(app.idleForMigration)
        await app.handleRemoteEvent(emit("removed", ["known"]))
        XCTAssertNil(app.sessions["known"])
        XCTAssertFalse(app.idleForMigration)
        await app.handleRemoteEvent(emit("removed", ["unknown"]))
        XCTAssertTrue(app.idleForMigration)
        for id in ["known", "unknown"] {
            await app.handleRemoteEvent(emit("added", [["sessionId": .string(id), "running": false]]))
            XCTAssertEqual(app.sessions[id]?.running, false)
        }
        XCTAssertTrue(app.idleForMigration)
    }

    @MainActor
    func testDetachedChildHistoryStaysVisibleWithoutBlockingRestoreOrAReattach() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        defer { app.retire() }
        let child: JSON = ["sessionId": "child", "origin": "subagent", "parentSessionId": "root",
                           "running": true, "agentAvailable": true]
        await app.handleRemoteEvent(emit("added", [child]))
        XCTAssertFalse(app.idleForMigration)
        await app.handleRemoteEvent(emit("removed", ["child"]))
        XCTAssertEqual(app.sessions["child"]?.agentAvailable, false)
        XCTAssertEqual(app.sessions["child"]?.running, false)
        XCTAssertTrue(app.idleForMigration)
        await app.handleRemoteEvent(emit("added", [child]))
        XCTAssertEqual(app.sessions["child"]?.running, true)
        XCTAssertFalse(app.idleForMigration)
    }
}
