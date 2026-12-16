import ActivityKit
import XCTest
@testable import DshIOS

final class ContinuedTurnLeaseTests: XCTestCase {
    private func outcome(_ turn: Int, _ phase: String) -> TurnOutcome? {
        TurnOutcome(["turn": .number(Double(turn)), "phase": .string(phase)])
    }

    // Keep the widget's wire contract separate from the continued-processing
    // lease. A stock island's .done is an idle handoff, not evidence of success.
    func testAgentActivityRoundTripsStockPhasesAndTiming() throws {
        typealias State = DshActivityAttributes.ContentState
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for phase in [State.Phase.running, .approval, .question, .done] {
            let state = State(
                phase: phase, sessionId: "chat", title: "购物车", others: phase == .done ? 0 : 2,
                detail: phase == .question ? "继续？" : nil,
                step: phase == .running ? "思考中" : nil,
                stepSymbol: phase == .running ? "sparkles" : nil,
                approval: phase == .approval ? .init(eventId: "request", agentId: "chat") : nil,
                startedAt: start, endedAt: phase == .done ? start.addingTimeInterval(12) : nil
            )
            let data = try JSONEncoder().encode(state)
            XCTAssertEqual(try JSONDecoder().decode(State.self, from: data), state)
            XCTAssertEqual(DshLink(url: state.url), .session("chat"))
        }
    }

    func testRemoteApprovalAndLocalSessionWithSameIDDoNotShareARoute() throws {
        let remote = RemoteStore.selection("chat")
        let state = DshActivityAttributes.ContentState(
            phase: .approval, sessionId: remote, title: "Remote", others: 1,
            approval: .init(eventId: "request", agentId: remote), startedAt: .now
        )
        let decoded = try JSONDecoder().decode(DshActivityAttributes.ContentState.self, from: JSONEncoder().encode(state))
        let approval = try XCTUnwrap(decoded.approval)
        XCTAssertEqual(approval.eventId, "request")
        XCTAssertEqual(RemoteStore.sessionId(of: approval.agentId), "chat")
        XCTAssertNil(RemoteStore.sessionId(of: "chat"))
        XCTAssertEqual(DshLink(url: decoded.url), .session(remote))
        XCTAssertNotEqual(decoded.url, DshLink.session("chat").url)
        XCTAssertNotEqual(decoded.url, DshLink.call.url)
        XCTAssertNotEqual(decoded.url, DshLink.review.url)
    }

    func testRemoteIslandAttentionRequiresOnlineFollowedWork() throws {
        func remote(_ status: String, online: Bool = true, takeover: Bool = true, archived: Bool = false) throws -> RemoteSession {
            try XCTUnwrap(RemoteSession([
                "id": "chat", "connectorId": "desktop", "runtimeId": "agent",
                "connectorStatus": online ? "online" : "offline", "takeover": .bool(takeover),
                "status": .string(status), "archived": .bool(archived)
            ]))
        }
        for status in ["running", "waiting", "pending", "waiting_approval"] {
            XCTAssertTrue(try remote(status).needsAttention)
            XCTAssertFalse(try remote(status, online: false).needsAttention)
            XCTAssertFalse(try remote(status, takeover: false).needsAttention)
            XCTAssertFalse(try remote(status, archived: true).needsAttention)
        }
        for status in ["idle", "error", "disconnected", "stopping", "blocked", "unknown"] {
            XCTAssertFalse(try remote(status).needsAttention)
        }
    }

    func testHostGraceWaitsForAllActiveOrStaleAgentActivitiesButNotRetainedCards() {
        XCTAssertFalse(BackgroundKeeper.needsActivityGrace([]))
        XCTAssertFalse(BackgroundKeeper.needsActivityGrace([.ended, .dismissed]))
        XCTAssertTrue(BackgroundKeeper.needsActivityGrace([.active]))
        XCTAssertTrue(BackgroundKeeper.needsActivityGrace([.stale]))
        XCTAssertTrue(BackgroundKeeper.needsActivityGrace([.ended, .active, .dismissed]))
    }

    func testSystemLeaseRejectsFailedAndCancelledTurnsDespiteConflictingSuccess() {
        for phase in ["failed", "cancelled"] {
            var lease = ContinuedTurnLease(running: ["bot"], outcomes: ["bot": outcome(7, "running")!])
            lease.observe(session: "bot", outcome: outcome(7, phase), isRunning: false)
            lease.observe(session: "bot", outcome: outcome(7, "completed"), isRunning: false)
            XCTAssertEqual(lease.success, false)
            XCTAssertEqual(lease.completed, 0)
            XCTAssertTrue(lease.completedTurns.isEmpty)
        }
    }

    func testSystemLeaseIgnoresDuplicateStartAndLateEventsAcrossQueuedHandoff() {
        var lease = ContinuedTurnLease(running: ["bot"], outcomes: ["bot": outcome(7, "running")!])
        lease.observe(session: "bot", outcome: outcome(7, "completed"), isRunning: true)
        lease.observe(session: "bot", outcome: outcome(8, "running"), isRunning: true)
        lease.observe(session: "bot", outcome: outcome(8, "running"), isRunning: true)
        for phase in ["running", "completed", "cancelled", "failed"] {
            lease.observe(session: "bot", outcome: outcome(7, phase), isRunning: true)
        }
        XCTAssertEqual(lease.count, 2)
        XCTAssertEqual(lease.completed, 1)
        XCTAssertTrue(lease.completedTurns.isEmpty)
        XCTAssertNil(lease.success)
        lease.observe(session: "bot", outcome: outcome(8, "completed"), isRunning: false)
        lease.observe(session: "bot", outcome: outcome(8, "completed"), isRunning: false)
        XCTAssertEqual(lease.completed, 2)
        XCTAssertEqual(lease.completedTurns, ["bot": 8])
        XCTAssertEqual(lease.success, true)
    }

    func testSystemLeaseRejectsUnknownOrMalformedTurnEvidence() {
        XCTAssertNil(TurnOutcome(["turn": 0, "phase": "completed"]))
        XCTAssertNil(TurnOutcome(["turn": .number(1.5), "phase": "completed"]))
        XCTAssertNil(TurnOutcome(["turn": 1, "phase": "done"]))
        XCTAssertNil(TurnOutcome(["turn": "1", "phase": "running"]))
        var lease = ContinuedTurnLease(running: ["bot"])
        lease.observe(session: "bot", outcome: nil, isRunning: false)
        lease.observe(session: "other", outcome: outcome(1, "completed"), isRunning: false)
        XCTAssertEqual(lease.count, 1)
        XCTAssertNil(lease.success)
    }

    func testOlderCompletionCannotFinishAnUnidentifiedRunningTurn() {
        var lease = ContinuedTurnLease(running: ["bot"], outcomes: ["bot": outcome(4, "completed")!])
        lease.observe(session: "bot", outcome: outcome(4, "completed"), isRunning: false)
        XCTAssertNil(lease.success)
        lease.observe(session: "bot", outcome: outcome(5, "running"), isRunning: true)
        lease.observe(session: "bot", outcome: outcome(5, "completed"), isRunning: false)
        XCTAssertEqual(lease.success, true)
    }

    func testMultipleSessionsAndCancellationCannotBeMaskedByLaterSuccess() {
        var lease = ContinuedTurnLease()
        lease.observe(session: "bot", outcome: outcome(2, "running"), isRunning: true)
        lease.observe(session: "child", outcome: outcome(1, "running"), isRunning: true)
        lease.observe(session: "bot", outcome: outcome(2, "completed"), isRunning: false)
        XCTAssertEqual(lease.completed, 1)
        XCTAssertNil(lease.success)
        lease.observe(session: "child", outcome: outcome(1, "cancelled"), isRunning: false)
        lease.observe(session: "child", outcome: outcome(2, "running"), isRunning: true)
        lease.observe(session: "child", outcome: outcome(2, "completed"), isRunning: false)
        XCTAssertEqual(lease.success, false)
    }

    func testLiveStartCanArriveBeforeSessionStatusButBaselineCannotEnrollIdleSessions() {
        var lease = ContinuedTurnLease(running: ["bot"], outcomes: ["bot": outcome(1, "running")!])
        lease.observe(session: "unrelated", outcome: outcome(7, "running"), isRunning: false)
        lease.observe(session: "child", outcome: outcome(1, "running"), isRunning: false, liveStart: true)
        lease.observe(session: "bot", outcome: outcome(1, "completed"), isRunning: false)
        XCTAssertEqual(lease.count, 2)
        XCTAssertNil(lease.success)
        lease.observe(session: "child", outcome: outcome(1, "completed"), isRunning: false)
        XCTAssertEqual(lease.success, true)
    }

    func testSuccessiveTurnsPreserveProgressButCannotHideAnUnobservedEnd() {
        var lease = ContinuedTurnLease(running: ["bot"], outcomes: ["bot": outcome(1, "running")!])
        lease.observe(session: "bot", outcome: outcome(1, "completed"), isRunning: true)
        lease.observe(session: "bot", outcome: outcome(2, "running"), isRunning: true)
        XCTAssertEqual(lease.completed, 1)
        XCTAssertEqual(lease.count, 2)
        XCTAssertNil(lease.success)
        lease.observe(session: "bot", outcome: outcome(3, "running"), isRunning: true)
        lease.observe(session: "bot", outcome: outcome(2, "completed"), isRunning: false)
        lease.observe(session: "bot", outcome: outcome(3, "completed"), isRunning: false)
        XCTAssertEqual(lease.completed, 2)
        XCTAssertEqual(lease.count, 3)
        XCTAssertNil(lease.success)
    }

    func testInterruptionPreventsAReplayFromCertifyingTheWholeRequest() {
        var lease = ContinuedTurnLease(running: ["bot"], outcomes: ["bot": outcome(1, "running")!])
        lease.markEvidenceInterrupted()
        lease.observe(session: "bot", outcome: outcome(1, "completed"), isRunning: false)
        XCTAssertEqual(lease.completed, 1)
        XCTAssertNil(lease.success)
    }
}
