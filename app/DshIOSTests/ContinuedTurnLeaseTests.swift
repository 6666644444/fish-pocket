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

    func testStaleActivityIsUpdatedInsteadOfStartingADuplicate() {
        XCTAssertTrue(LiveActivityController.canUpdate(.active))
        XCTAssertTrue(LiveActivityController.canUpdate(.stale))
        XCTAssertFalse(LiveActivityController.canUpdate(.ended))
        XCTAssertFalse(LiveActivityController.canUpdate(.dismissed))
    }

    func testLiveCompletionClearsPrivateDetailsOnlyAfterMatchingEnd() throws {
        let start = Date(timeIntervalSince1970: 100)
        let idle = start.addingTimeInterval(42)
        let state = LiveActivityController.State(
            phase: .approval, sessionId: "first", title: "Chat", others: 2,
            detail: "previous approval", step: "previous step", stepSymbol: "doc.text",
            approval: .init(eventId: "request", agentId: "first"), startedAt: start
        )
        let tracked: LiveActivityController.FocusedTurn = ("first", 7, 3)
        func next(_ current: LiveActivityController.State, _ phase: String,
                  at time: Date) -> LiveActivityController.State? {
            LiveActivityController.localCompletion(of: current, tracked: tracked,
                outcome: outcome(7, phase), generation: 3, systemHandled: false,
                hasPendingWork: false, at: time)
        }

        // The list may go idle before the projection delivers turn/end.
        XCTAssertNil(next(state, "running", at: idle))
        let done = try XCTUnwrap(next(state, "completed", at: idle))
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
        XCTAssertNil(next(done, "completed", at: later))
        XCTAssertNil(next(done, "failed", at: later))
    }

    func testLiveCompletionRequiresTheSameTurnAndStreamWithoutASecondOwner() {
        let state = LiveActivityController.State(
            phase: .running, sessionId: "local", title: "Chat", others: 0, startedAt: .now
        )
        func result(_ outcome: TurnOutcome?, tracked: LiveActivityController.FocusedTurn? = ("local", 9, 1),
                    generation: UInt64 = 1, system: Bool = false, pending: Bool = false) -> LiveActivityController.State? {
            LiveActivityController.localCompletion(of: state, tracked: tracked, outcome: outcome,
                generation: generation, systemHandled: system, hasPendingWork: pending, at: .now)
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
        XCTAssertNil(LiveActivityController.localCompletion(of: state, tracked: second,
            outcome: oldEnd, generation: 5, systemHandled: false,
            hasPendingWork: false, at: .now))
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

    func testRemoteIdleHandoffNeedsANewEndSequenceAndTheSameOwner() throws {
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
        XCTAssertEqual(ended.phase, .done)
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
    func testRemoteApprovalReadExpiresOnRevocationOrWaitingSessionReplacement() throws {
        let session = try XCTUnwrap(RemoteSession([
            "id": "chat", "connectorId": "desktop", "runtimeId": "agent", "updatedSeq": 8,
            "connectorStatus": "online", "takeover": true, "status": "waiting_approval"
        ]))
        let device = try XCTUnwrap(RemoteDevice(["id": "desktop", "status": "online"]))
        let read = RemoteRequestRead(session)
        XCTAssertTrue(read.matches(session, device: device))
        XCTAssertFalse(read.matches(nil, device: device))
        XCTAssertFalse(read.matches(session, device: nil))
        var offline = device
        offline.online = false
        XCTAssertFalse(read.matches(session, device: offline))
        let other = try XCTUnwrap(RemoteDevice(["id": "other", "status": "online"]))
        XCTAssertFalse(read.matches(session, device: other))

        let changes: [(inout RemoteSession) -> Void] = [
            { $0.updatedSeq += 1 }, { $0.takeover = false }, { $0.archived = true },
            { $0.deviceOnline = false }, { $0.status = .idle },
            { $0.deviceId = "other" }, { $0.agentId = "other" }
        ]
        for change in changes {
            var next = session
            change(&next)
            XCTAssertFalse(read.matches(next, device: device))
        }
    }

    @MainActor
    func testRemoteApprovalsIgnoreForeignNoticesAndSerializeLockScreenAnswers() throws {
        let session = try XCTUnwrap(RemoteSession([
            "id": "chat", "connectorId": "desktop", "runtimeId": "agent", "updatedSeq": 8,
            "connectorStatus": "online", "takeover": true, "status": "waiting_approval"
        ]))
        let device = try XCTUnwrap(RemoteDevice(["id": "desktop", "status": "online"]))
        let read = RemoteRequestRead(session)
        func approval(_ id: String) throws -> RemoteNotice {
            try XCTUnwrap(RemoteNotice([
                "noticeId": "ask", "sessionId": .string(id), "type": "interaction",
                "status": "open", "interactionType": "approval",
                "actions": [["actionId": "approve", "style": "primary"], ["actionId": "reject"]]
            ]))
        }
        let foreign = try approval("other"), ours = try approval("chat")
        XCTAssertNil(read.preferred([foreign]))
        XCTAssertEqual(read.preferred([foreign, ours]), ours)
        var pending = Set<RemoteRequestRead.AnswerKey>()
        @MainActor func submit(_ notice: RemoteNotice, _ current: RemoteSession, event: String = "ask",
                               allow: Bool = true, owner: RemoteRequestRead? = nil) -> String? {
            (owner ?? read).beginAnswer(notice, event: event, allow: allow, session: current,
                                        device: device, pending: &pending)?.action
        }
        var revoked = session
        revoked.takeover = false
        XCTAssertNil(submit(ours, revoked))
        XCTAssertNil(submit(foreign, session))
        XCTAssertNil(submit(ours, session, event: "another"))
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(submit(ours, session), "approve")
        XCTAssertNil(submit(ours, session, allow: false))
        var newer = session
        newer.updatedSeq += 1
        let replacement = RemoteRequestRead(newer)
        XCTAssertNil(submit(ours, newer, allow: false, owner: replacement))
        XCTAssertEqual(pending.count, 1)
        pending.removeAll()
        XCTAssertEqual(submit(ours, newer, allow: false, owner: replacement), "reject")
        XCTAssertNil(submit(ours, newer, owner: replacement))
    }

    @MainActor
    func testDelayedWindowsCannotReplaceANewerEngineOrRetireItTwice() throws {
        let connection = EngineConnection()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:1"))
        let first = try XCTUnwrap(connection.beginConnection(to: url, generation: 1))
        XCTAssertTrue(connection.publish(first))
        XCTAssertNil(connection.beginConnection(to: url, generation: 1))
        XCTAssertFalse(first.isRetired)

        let waiting = try XCTUnwrap(connection.beginConnection(to: url, generation: 2))
        XCTAssertTrue(first.isRetired)
        XCTAssertNil(first.backgroundKeeper)
        let latest = try XCTUnwrap(connection.beginConnection(to: url, generation: 3))
        XCTAssertTrue(waiting.isRetired)
        XCTAssertFalse(connection.publish(waiting))
        XCTAssertNil(connection.beginConnection(to: url, generation: 2))
        XCTAssertTrue(connection.publish(latest))
        XCTAssertFalse(connection.publish(first))
        XCTAssertNil(connection.beginConnection(to: url, generation: 1))
        XCTAssertTrue(connection.app === latest)
        XCTAssertFalse(latest.isRetired)
        XCTAssertTrue(latest.backgroundKeeper === BackgroundKeeper.shared)
    }

    @MainActor
    func testRetiredEngineCannotClearNewTurnEvidenceAfterSuspension() async throws {
        let connection = EngineConnection()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:1"))
        let old = try XCTUnwrap(connection.beginConnection(to: url, generation: 7))
        XCTAssertTrue(connection.publish(old))
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let late = Task { @MainActor in
            signal.finish()
            for await _ in gate { break }
            old.backgroundKeeper?.invalidateTurnOutcomes()
            old.backgroundKeeper?.markContinuedOutcomeUncertain()
            old.retire()
        }
        for await _ in started { break }
        let next = try XCTUnwrap(connection.beginConnection(to: url, generation: 8))
        XCTAssertTrue(connection.publish(next))
        let keeper = try XCTUnwrap(next.backgroundKeeper)
        let generation = keeper.turnEvidenceGeneration
        release.finish()
        await late.value
        XCTAssertEqual(keeper.turnEvidenceGeneration, generation)
        XCTAssertTrue(connection.app === next)
        XCTAssertNil(old.backgroundKeeper)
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
        XCTAssertFalse(controller.hasPendingEnd)

        let first = controller.finishActivity {
            for await _ in firstRelease { break }
        }
        let second = controller.finishActivity {
            for await _ in secondRelease { break }
        }
        XCTAssertTrue(controller.hasPendingEnd)

        firstContinuation.finish()
        await first.value
        XCTAssertTrue(controller.hasPendingEnd)

        secondContinuation.finish()
        await second.value
        XCTAssertFalse(controller.hasPendingEnd)
    }

    @MainActor
    func testCancelledIdleEndCannotFinishResumedWorkAndDismissalWaitsForEnd() async {
        let controller = LiveActivityController()
        var writes = [String]()
        let (gate, release) = AsyncStream<Void>.makeStream()
        controller.enqueueUpdate {
            for await _ in gate { break }
            writes.append("approval")
        }
        let idle = controller.enqueueUpdate { writes.append("stale-end") }
        idle.cancel()
        controller.enqueueUpdate { writes.append("new-turn") }
        let end = controller.finishActivity { writes.append("end") }
        controller.finishActivity { writes.append("dismiss") }
        release.finish()
        await end.value
        await controller.drainUpdates()
        XCTAssertEqual(writes, ["approval", "new-turn", "end", "dismiss"])
        XCTAssertFalse(controller.hasPendingEnd)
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
