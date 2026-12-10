import XCTest
@testable import DshIOS

final class ContinuedTurnLeaseTests: XCTestCase {
    private func outcome(_ turn: Int, _ phase: String) -> TurnOutcome? {
        TurnOutcome(["turn": .number(Double(turn)), "phase": .string(phase)])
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
