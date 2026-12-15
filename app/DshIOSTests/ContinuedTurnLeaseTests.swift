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

    func testQueuedHandoffCannotReuseThePrecedingCompletionBeforeItsOwnStart() {
        let first: LiveActivityController.FocusedTurn = ("chat", 1, 5)
        let oldEnd = outcome(1, "completed")
        func focus(_ previous: LiveActivityController.FocusedTurn, _ current: TurnOutcome?,
                   resuming: Bool = false, generation: UInt64 = 5) -> LiveActivityController.FocusedTurn {
            LiveActivityController.focus("chat", previous: previous, outcome: current,
                                         generation: generation, resuming: resuming)
        }
        XCTAssertEqual(focus(first, oldEnd).turn, 1) // End can also arrive before idle.
        let second = focus(first, oldEnd, resuming: true)
        XCTAssertNil(second.turn)
        XCTAssertNil(focus(second, oldEnd).turn)
        XCTAssertNil(focus(second, outcome(2, "completed")).turn)
        XCTAssertEqual(focus(second, outcome(2, "running")).turn, 2)
        XCTAssertEqual(focus(first, outcome(1, "running"), resuming: true, generation: 6).generation, 5)
        let state = LiveActivityController.State(
            phase: .running, sessionId: "chat", title: "Chat", others: 0, startedAt: .now
        )
        for preview in [true, false] {
            XCTAssertNil(LiveActivityController.localCompletion(of: state, tracked: second,
                outcome: oldEnd, generation: 5, systemHandled: false,
                hasPendingWork: false, at: .now, forUpdate: preview))
        }
    }

    func testQueueTakeoverRejectsALaggingRunningProjectionButNormalPauseKeepsIt() {
        let old: LiveActivityController.FocusedTurn = ("chat", 8, 1)
        let running = outcome(8, "running")
        XCTAssertEqual(LiveActivityController.focus("chat", previous: old, outcome: running,
            generation: 1, resuming: true).turn, 8)
        let waiting = LiveActivityController.focus("chat", previous: old, outcome: running,
            generation: 1, resuming: true, afterQueuedTurn: 8)
        XCTAssertNil(waiting.turn)
        for stale in [running, outcome(8, "completed"), outcome(9, "completed")] {
            XCTAssertNil(LiveActivityController.focus("chat", previous: waiting, outcome: stale,
                generation: 1, resuming: false, afterQueuedTurn: 8).turn)
        }
        XCTAssertEqual(LiveActivityController.focus("chat", previous: waiting, outcome: outcome(9, "running"),
            generation: 1, resuming: false, afterQueuedTurn: 8).turn, 9)
    }

    func testRemoteEndNeedsANewSequenceAndCannotClaimSuccess() throws {
        func remote(_ status: String, _ end: JSON) throws -> RemoteSession {
            try XCTUnwrap(RemoteSession([
                "id": "chat", "connectorId": "desktop", "runtimeId": "agent",
                "connectorStatus": "online", "takeover": true,
                "latestTurnEndSeq": end, "status": .string(status)
            ]))
        }
        let tracked = try XCTUnwrap(LiveActivityController.RemoteFocus(try remote("running", 4)))
        let state = LiveActivityController.State(
            phase: .approval, sessionId: RemoteStore.selection("chat"), title: "Remote", others: 1,
            detail: "old request", approval: .init(eventId: "request", agentId: "chat"), startedAt: .now
        )
        func result(_ current: RemoteSession) -> LiveActivityController.State? {
            LiveActivityController.remoteEnd(of: state, tracked: tracked, current: current, at: .now)
        }
        let idle = try remote("idle", 5)
        let ended = try XCTUnwrap(result(idle))
        XCTAssertEqual(ended.phase, .ended)
        XCTAssertNil(ended.detail)
        XCTAssertNil(ended.approval)
        XCTAssertEqual(ended.others, 0)
        XCTAssertNotNil(ended.endedAt)
        for status in ["stopping", "blocked", "disconnected", "error", "unknown", "running", "waiting_approval"] {
            XCTAssertNil(result(try remote(status, 5)))
        }
        for seq: JSON in [4, 3, .null, .number(5.5)] { XCTAssertNil(result(try remote("idle", seq))) }
        XCTAssertNil(LiveActivityController.RemoteFocus(try remote("running", .null)))
        XCTAssertNil(LiveActivityController.RemoteFocus(try remote("idle", 0)))
        var other = state
        other.sessionId = RemoteStore.selection("other")
        XCTAssertNil(LiveActivityController.remoteEnd(of: other, tracked: tracked, current: idle, at: .now))
        XCTAssertNil(LiveActivityController.remoteEnd(of: state, tracked: nil, current: idle, at: .now))
        var changed = idle
        changed.archived = true
        XCTAssertNil(result(changed))
        changed = idle
        changed.takeover = false
        XCTAssertNil(result(changed))
        changed = idle
        changed.deviceOnline = false
        XCTAssertNil(result(changed))
        changed = idle
        changed.deviceId = "other"
        XCTAssertNil(result(changed))
        changed = idle
        changed.agentId = "other"
        XCTAssertNil(result(changed))
    }

    @MainActor
    func testActivityUpdatesCannotOvertakeEachOtherOrRaceEnd() async {
        let controller = LiveActivityController()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        var order = [String]()
        controller.enqueueUpdate {
            order.append("approval-start")
            signal.finish()
            for await _ in gate { break }
            order.append("approval-end")
        }
        controller.enqueueUpdate {
            order.append("completion")
            // A new session may take over while the idle handoff is draining.
            controller.enqueueUpdate { order.append("new-turn") }
        }
        let drain = Task { @MainActor in
            await controller.drainUpdates()
            order.append("end")
        }
        for await _ in started { break }
        XCTAssertEqual(order, ["approval-start"])
        release.finish()
        await drain.value
        XCTAssertEqual(order, ["approval-start", "approval-end", "completion", "new-turn", "end"])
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
