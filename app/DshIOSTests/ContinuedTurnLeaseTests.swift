import XCTest
@testable import DshIOS

final class ContinuedTurnLeaseTests: XCTestCase {
    private func outcome(_ turn: Int, _ phase: String) -> TurnOutcome? {
        TurnOutcome(["turn": .number(Double(turn)), "phase": .string(phase)])
    }

    func testLiveCompletionUpdatesOnceBeforeEndAndClearsPrivateDetails() throws {
        let start = Date(timeIntervalSince1970: 100)
        let idle = start.addingTimeInterval(42)
        let state = LiveActivityController.State(
            phase: .approval, sessionId: "first", title: "Chat", others: 2,
            detail: "previous approval", step: "previous step", stepSymbol: "doc.text",
            approval: .init(eventId: "request", agentId: "first"), startedAt: start
        )
        let tracked: LiveActivityController.FocusedTurn = ("first", 7, 3)
        func next(_ current: LiveActivityController.State, _ phase: String,
                  at time: Date, forUpdate: Bool) -> LiveActivityController.State? {
            LiveActivityController.localCompletion(of: current, tracked: tracked,
                outcome: outcome(7, phase), generation: 3, systemHandled: false,
                hasPendingWork: false, at: time, forUpdate: forUpdate)
        }

        // The list may go idle before the projection delivers turn/end.
        XCTAssertNil(next(state, "running", at: idle, forUpdate: true))
        let done = try XCTUnwrap(next(state, "completed", at: idle, forUpdate: true))
        XCTAssertEqual(done.phase, .done)
        XCTAssertEqual(done.sessionId, "first")
        XCTAssertEqual(done.title, "Chat")
        XCTAssertEqual(done.startedAt, start)
        XCTAssertEqual(done.endedAt, idle)
        XCTAssertEqual(done.others, 0)
        XCTAssertNil(done.detail)
        XCTAssertNil(done.step)
        XCTAssertNil(done.stepSymbol)
        XCTAssertNil(done.approval)
        let later = idle.addingTimeInterval(6)
        XCTAssertNil(next(done, "completed", at: later, forUpdate: true))
        XCTAssertEqual(next(done, "completed", at: later, forUpdate: false), done)
        XCTAssertNil(next(done, "failed", at: later, forUpdate: false))
    }

    func testLiveCompletionRequiresTheSameTurnAndStreamWithoutASecondOwner() {
        let state = LiveActivityController.State(
            phase: .running, sessionId: "local", title: "Chat", others: 0, startedAt: .now
        )
        for preview in [true, false] {
            func result(_ outcome: TurnOutcome?, tracked: LiveActivityController.FocusedTurn? = ("local", 9, 1),
                        generation: UInt64 = 1, system: Bool = false, pending: Bool = false) -> LiveActivityController.State? {
                LiveActivityController.localCompletion(of: state, tracked: tracked, outcome: outcome,
                    generation: generation, systemHandled: system, hasPendingWork: pending, at: .now, forUpdate: preview)
            }
            let completed = outcome(9, "completed")
            XCTAssertEqual(result(completed)?.phase, .done)
            XCTAssertNil(result(nil))
            for phase in ["running", "failed", "cancelled", "interrupted"] {
                XCTAssertNil(result(outcome(9, phase)))
            }
            XCTAssertNil(result(completed, tracked: nil))
            XCTAssertNil(result(completed, tracked: ("other", 9, 1)))
            XCTAssertNil(result(outcome(8, "completed")))
            XCTAssertNil(result(outcome(10, "completed")))
            XCTAssertNil(result(completed, generation: 2))
            XCTAssertNil(result(completed, system: true))
            XCTAssertNil(result(completed, pending: true))
        }
    }

    @MainActor
    func testLiveActivityKeepsBackgroundGraceUntilEveryEndReturns() async {
        let controller = LiveActivityController()
        let (firstRelease, firstContinuation) = AsyncStream<Void>.makeStream()
        let (secondRelease, secondContinuation) = AsyncStream<Void>.makeStream()
        XCTAssertFalse(controller.needsBackgroundGrace)

        let first = controller.finishActivity {
            for await _ in firstRelease { break }
        }
        let second = controller.finishActivity {
            for await _ in secondRelease { break }
        }
        XCTAssertTrue(controller.needsBackgroundGrace)

        firstContinuation.finish()
        await first.value
        XCTAssertTrue(controller.needsBackgroundGrace)

        secondContinuation.finish()
        await second.value
        XCTAssertFalse(controller.needsBackgroundGrace)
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
