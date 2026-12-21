import ActivityKit
import Foundation
import Observation
import SwiftUI

/// Mirrors agent work onto one Live Activity while the user is away from it: the phone's own
/// sessions, and the ones on a computer that the phone answers for (`RemoteStore.attention`).
/// A turn that starts and ends in front of them shows nothing: the activity is
/// started as the app leaves the screen (the last moment iOS allows it), or
/// once work has gone on for a while, then updated as sessions run, wait for
/// approval or ask a question, and ended a little after all is idle. 已完成
/// stays on the lock screen only if they were away, until they come back.
/// Updates are local; the engine keeps running off screen (BackgroundKeeper),
/// so no push service is involved.
@MainActor
final class LiveActivityController {
    typealias State = DshActivityAttributes.ContentState

    typealias FocusedTurn = (session: String, turn: Int?, generation: UInt64)

    /// Work that runs longer than this gets an activity even if the app stays on screen.
    private static let startDelay = Duration.seconds(10)

    static let shared = LiveActivityController()

    private weak var app: AppModel?
    private var activity: Activity<DshActivityAttributes>?
    private var last: State?
    // The latest requested state can still be waiting behind an ActivityKit write.
    private var submitted: State?
    private var updateTail: Task<Void, Never>?
    private var focusedTurn: FocusedTurn?
    // If a queued item takes over during idle, the old running projection
    // can lag behind the session list. Wait for a strictly newer start.
    private var queuedAfterTurn: Int?
    private var focusedRemote: RemoteFocus?
    // Sign-out/re-adoption replaces the client; don't retain it or any account credentials.
    private weak var focusedClient: RemoteClient?
    private var activitiesEnding = 0
    var hasPendingEnd: Bool { activitiesEnding > 0 }
    private var cleaned = false
    /// The session list briefly reads idle between a prompt and its turn; end only after a quiet spell.
    private var pendingFinish: Task<Void, Never>?
    private var pendingStart: Task<Void, Never>?
    /// When the work behind `pendingStart` began, so the timer counts from there.
    private var runStartedAt: Date?
    /// 已完成 still on the lock screen; a return to the app clears it.
    private var finished: Activity<DshActivityAttributes>?
    private var onScreen = true
    /// The latest running session of this phone, followed while it runs so its current step can
    /// show even when no page has it open (`localSessions` keeps it, as a page does).
    private var held: SessionModel?
    /// When the activity was last updated; a new step alone waits out `stepInterval` from then.
    private var lastSent = Date.distantPast
    private var pendingStep: Task<Void, Never>?
    /// ActivityKit budgets updates: a turn of dozens of tool calls must not send one per call.
    private static let stepInterval: TimeInterval = 1.5

    init() {}

    func detach(_ app: AppModel) {
        guard self.app === app else { return }
        hold(nil)
        retire()
        self.app = nil
        DshActivityBridge.handler = nil
    }

    func attach(_ app: AppModel) {
        guard TurnBanner.hasIsland else { return }
        guard !app.isRetired, self.app !== app else { return }
        hold(nil)
        retire()
        self.app = app
        DshActivityBridge.handler = { [weak app] eventId, agentId, allow in
            guard let app, !app.isRetired else { return }
            if let remote = RemoteStore.sessionId(of: agentId) {
                _ = await app.remote.answer(session: remote, request: eventId, allow: allow)
                return
            }
            guard app.connected, let approval = app.approvals[agentId]?.first(where: { $0.id == eventId }) else { return }
            await app.answerApproval(approval, session: agentId, allow: allow)
        }
        if !cleaned {
            // Left over from a previous launch: nothing updates them any more.
            cleaned = true
            for stale in Activity<DshActivityAttributes>.activities {
                finishActivity { await stale.end(nil, dismissalPolicy: .immediate) }
            }
        }
        observe()
    }

    func scenePhaseChanged(to phase: ScenePhase) {
        onScreen = phase == .active
        if onScreen { dismissFinished() }
        if let app {
            // The scheduled observation may still be waiting when the scene leaves the screen.
            apply(currentState(in: app, held: held))
        }
    }

    private func currentState(in app: AppModel, held: SessionModel?) -> State? {
        CallCenter.shared.active ? nil : Self.state(of: app, held: held)
    }

    /// Re-derive on every change of what the state reads (sessions, approvals, projections, and
    /// the last block of the session followed for its step).
    private func observe() {
        guard let app else { return }
        // Before the pass below, so it reads the blocks of the session followed now. The pass
        // reads the session list too: a change there comes back here to follow another.
        hold(Self.runningSessions(in: app).first?.id)
        let held = held
        // A voice call has its own activity (`CallActivity`): the agent's waits until it ends.
        let next = withObservationTracking {
            let state = currentState(in: app, held: held)
            // Session status and the durable end arrive independently. Keep observing
            // the last local turn while idle, including a queued reply taking over.
            if let id = state?.sessionId ?? last?.sessionId, RemoteStore.sessionId(of: id) == nil {
                _ = app.control(id, "fireflyTurnOutcome")
                if state == nil { _ = app.control(id, "inbox") }
            }
            return state
        } onChange: { [weak self, weak app] in
            // Not at once: what it reads changes with every piece of a reply as it streams, and
            // the activity is not drawn that often. A few times a second is as fresh as it shows.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, let app, self.app === app else { return }
                self.observe()
            }
        }
        apply(next)
    }

    /// Follows the session whose step the activity shows.
    private func hold(_ id: String?) {
        guard let app else { return }
        let id = ActivityAuthorizationInfo().areActivitiesEnabled ? id : nil
        // The engine went (`localSessions` cleared): the model held is gone with it.
        let kept = held.map { model in app.localSessions.all.contains { $0 === model } } ?? false
        guard held?.sessionId != id || (id != nil && !kept) else { return }
        if let held, kept { app.localSessions.release(held.sessionId) }
        held = id.map { id in
            app.localSessions.acquire(id) {
                let session = SessionModel(sessionId: id, app: app)
                session.subagentAddress = app.subagentAddress(for: id)
                return session
            }
        }
    }

    private func apply(_ next: State?, startNow: Bool = false) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            retire()
            return
        }
        guard var next else {
            pendingStep?.cancel()
            pendingStep = nil
            pendingStart?.cancel()
            pendingStart = nil
            runStartedAt = nil
            guard activity != nil else {
                resetFocus()
                return
            }
            if let tracked = focusedTurn, let turn = tracked.turn,
               app?.control(tracked.session, "inbox")?["next-turn"].array.contains(where: {
                   $0["source"]["kind"].string != "user-question-reply"
               }) == true {
                queuedAfterTurn = turn
            }
            guard pendingFinish == nil else { return }
            let idleAt = Date.now
            pendingFinish = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled, let self else { return }
                // The timer and its queued end are both cancellable until submission.
                self.pendingFinish = self.enqueueUpdate { [weak self] in
                    await self?.finish(at: idleAt)
                }
            }
            return
        }
        track(next)
        pendingFinish?.cancel()
        pendingFinish = nil
        if let activity, Self.canUpdate(activity.activityState) {
            next.startedAt = last?.startedAt ?? next.startedAt
            guard next != last || next != submitted else { return }
            // A new step of the same session waits its turn; anything else goes at once.
            if var moved = last {
                moved.step = next.step
                moved.stepSymbol = next.stepSymbol
                let wait = Self.stepInterval - Date.now.timeIntervalSince(lastSent)
                if moved == next, wait > 0 {
                    // The one waiting sends whatever is wanted when it wakes.
                    guard pendingStep == nil else { return }
                    pendingStep = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(wait))
                        guard !Task.isCancelled, let self else { return }
                        self.pendingStep = nil
                        if let app = self.app { self.apply(self.currentState(in: app, held: self.held)) }
                    }
                    return
                }
            }
            pendingStep?.cancel()
            pendingStep = nil
            last = next
            lastSent = .now
            enqueueUpdate { [weak self, next] in
                guard let self, self.activity?.id == activity.id, Self.canUpdate(activity.activityState),
                      self.last == next, self.submitted != next, let app = self.app,
                      var current = self.currentState(in: app, held: self.held) else { return }
                current.startedAt = next.startedAt
                guard current == next else { return }
                let previous = self.submitted
                let alert = next.phase == .approval &&
                    (previous?.phase != .approval || previous?.approval != next.approval || previous?.sessionId != next.sessionId)
                    ? AlertConfiguration(title: "等你允许", body: "\(next.title)：\(next.detail ?? "")", sound: .default)
                    : nil
                self.submitted = next
                await activity.update(ActivityContent(state: next, staleDate: nil), alertConfiguration: alert)
            }
        } else if onScreen && !startNow {
            guard pendingStart == nil else { return }
            runStartedAt = .now
            pendingStart = Task { [weak self] in
                try? await Task.sleep(for: Self.startDelay)
                guard !Task.isCancelled, let self, let app = self.app else { return }
                self.pendingStart = nil
                self.apply(self.currentState(in: app, held: self.held), startNow: true)
            }
        } else {
            start(next)
        }
    }

    private func start(_ current: State) {
        pendingStart?.cancel()
        pendingStart = nil
        dismissFinished()
        var state = current
        state.startedAt = runStartedAt ?? state.startedAt
        do {
            activity = try Activity.request(attributes: DshActivityAttributes(), content: ActivityContent(state: state, staleDate: nil))
            last = state
            submitted = state
            lastSent = .now
        } catch {
            // Off screen a new activity cannot start; the next change on screen tries again.
            NSLog("[live-activity] not started: %@", String(describing: error))
            activity = nil
            last = nil
            submitted = nil
        }
    }

    private func resetFocus() {
        focusedTurn = nil
        queuedAfterTurn = nil
        focusedClient = nil
        focusedRemote = nil
    }

    private func track(_ next: State) {
        guard let app else { return }
        if let id = RemoteStore.sessionId(of: next.sessionId) {
            resetFocus()
            if let session = app.remote.sessions[id], app.remote.device(session.deviceId)?.online == true {
                focusedClient = app.remote.client
                focusedRemote = RemoteFocus(session)
            }
            return
        }
        focusedClient = nil
        focusedRemote = nil
        if focusedTurn?.session != next.sessionId { queuedAfterTurn = nil }
        focusedTurn = Self.focus(next.sessionId, previous: focusedTurn,
            outcome: TurnOutcome(app.control(next.sessionId, "fireflyTurnOutcome")),
            generation: BackgroundKeeper.shared.turnEvidenceGeneration,
            resuming: pendingFinish != nil, afterQueuedTurn: queuedAfterTurn)
        if focusedTurn?.turn != nil { queuedAfterTurn = nil }
    }

    private func completion(of state: State, at endedAt: Date) -> State? {
        guard let app, !CallCenter.shared.active else { return nil }
        let id = state.sessionId
        if let remote = RemoteStore.sessionId(of: id) {
            // The remote dashboard reports an end sequence, not a local turn result.
            guard let client = focusedClient, client === app.remote.client,
                  let session = app.remote.sessions[remote],
                  app.remote.device(session.deviceId)?.online == true else { return nil }
            return Self.remoteEnd(of: state, tracked: focusedRemote, current: session, at: endedAt)
        }
        guard app.connected, app.sessions[id]?.running == false else { return nil }
        let keeper = BackgroundKeeper.shared
        let outcome = TurnOutcome(app.control(id, "fireflyTurnOutcome"))
        let pending = queuedAfterTurn != nil || app.control(id, "inbox")?["next-turn"].array.isEmpty == false ||
            app.sessions.values.contains { $0.running && $0.isSubagent && app.rootSession(of: $0.id) == id }
        let handled = outcome.map { keeper.showedSystemCompletion(session: id, turn: $0.turn) } ?? false
        return Self.localCompletion(of: state, tracked: focusedTurn, outcome: outcome,
            generation: keeper.turnEvidenceGeneration, systemHandled: handled, hasPendingWork: pending, at: endedAt)
    }

    /// A queued turn can resume in the same session before its start reaches
    /// the control stream. Its predecessor's completed projection is not proof.
    nonisolated static func focus(
        _ session: String, previous: FocusedTurn?, outcome: TurnOutcome?, generation: UInt64, resuming: Bool,
        afterQueuedTurn: Int? = nil
    ) -> FocusedTurn {
        let same = previous?.session == session ? previous : nil
        if let afterQueuedTurn, same != nil, (outcome?.turn ?? 0) <= afterQueuedTurn {
            return (session, nil, generation)
        }
        if let outcome, outcome.phase == .running {
            if let same, same.turn == outcome.turn { return same }
            return (session, outcome.turn, generation)
        }
        if !resuming, let same { return same }
        return (session, nil, generation)
    }

    nonisolated static func localCompletion(
        of state: State, tracked: FocusedTurn?, outcome: TurnOutcome?,
        generation: UInt64, systemHandled: Bool, hasPendingWork: Bool, at endedAt: Date
    ) -> State? {
        guard let tracked, let turn = tracked.turn, tracked.session == state.sessionId, tracked.generation == generation,
              outcome?.turn == turn, outcome?.phase == .completed, !systemHandled, !hasPendingWork,
              state.phase != .done else { return nil }
        return terminal(state, at: endedAt)
    }

    struct RemoteFocus {
        let session: String
        let device: String
        let agent: String
        let endSequence: Int

        init?(_ value: RemoteSession) {
            guard value.needsAttention, let seq = value.reportedTurnEndSeq, seq >= 0 else { return nil }
            session = value.id
            device = value.deviceId
            agent = value.agentId
            endSequence = seq
        }
    }

    nonisolated static func remoteEnd(
        of state: State, tracked: RemoteFocus?, current: RemoteSession, at endedAt: Date
    ) -> State? {
        guard let tracked, state.sessionId == RemoteStore.selection(tracked.session),
              current.id == tracked.session, current.deviceId == tracked.device, current.agentId == tracked.agent,
              current.followed, current.deviceOnline, current.status == .idle,
              let seq = current.reportedTurnEndSeq, seq > tracked.endSequence else { return nil }
        return terminal(state, at: endedAt)
    }

    private nonisolated static func terminal(_ original: State, at endedAt: Date) -> State {
        var state = original
        state.phase = .done
        state.detail = nil
        state.step = nil
        state.stepSymbol = nil
        state.approval = nil
        state.others = 0
        state.endedAt = state.endedAt ?? endedAt
        return state
    }

    nonisolated static func canUpdate(_ state: ActivityState) -> Bool {
        state == .active || state == .stale
    }

    // Already at the head of the write queue. Re-read the model after waiting,
    // including the gap before the throttled observation callback runs.
    private func finish(at endedAt: Date) async {
        if let app, let next = currentState(in: app, held: held) {
            apply(next)
            return
        }
        pendingFinish = nil
        guard let activity, let state = last else { return }
        let done = completion(of: state, at: endedAt)
        self.activity = nil
        last = nil
        submitted = nil
        resetFocus()
        let retain = !onScreen && done != nil && Self.canUpdate(activity.activityState)
        if retain { finished = activity }
        let policy: ActivityUIDismissalPolicy = retain ? .after(.now.addingTimeInterval(5 * 60)) : .immediate
        activitiesEnding += 1
        await activity.end(done.map { ActivityContent(state: $0, staleDate: nil) }, dismissalPolicy: policy)
        didEnd()
    }

    private func retire() {
        pendingStart?.cancel()
        pendingStart = nil
        pendingFinish?.cancel()
        pendingFinish = nil
        pendingStep?.cancel()
        pendingStep = nil
        runStartedAt = nil
        resetFocus()
        last = nil
        submitted = nil
        if let activity {
            self.activity = nil
            finishActivity { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        dismissFinished()
    }

    // Main-actor isolation alone does not order ActivityKit calls across suspension.
    @discardableResult
    func enqueueUpdate(_ write: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let prior = updateTail
        let task = Task {
            await prior?.value
            guard !Task.isCancelled else { return }
            await write()
        }
        updateTail = task
        return task
    }

    func drainUpdates() async {
        while let tail = updateTail, !Task.isCancelled {
            await tail.value
            if tail == updateTail { updateTail = nil }
        }
    }

    @discardableResult
    func finishActivity(_ submitEnd: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        activitiesEnding += 1
        return enqueueUpdate {
            await submitEnd()
            self.didEnd()
        }
    }

    private func didEnd() {
        activitiesEnding -= 1
        BackgroundKeeper.shared.releaseIdleGrace()
    }

    private func dismissFinished() {
        guard let finished else { return }
        self.finished = nil
        finishActivity { await finished.end(nil, dismissalPolicy: .immediate) }
    }

    /// The focus: the oldest approval, then an open question, then the latest running session;
    /// at each step the phone's own before a computer's.
    private static func state(of app: AppModel, held: SessionModel?) -> State? {
        let running = runningSessions(in: app)
        // The last session projection may outlive its local event stream.
        // Remote attention is independent and can still be current.
        let approvals = app.connected ? app.approvals.filter { !$0.value.isEmpty } : [:]
        let questions = app.sessions.keys.filter { id in
            app.connected && app.control(id, "userQuestions")?["active"].array.isEmpty == false
        }.sorted()
        let away = app.remote.attention
        // A request not read yet is taken for an approval: that is what a session waits with, nearly always.
        let awayApproval = away.first { $0.waiting && app.remote.requests[$0.id]?.isApproval != false }
        let awayQuestion = away.first { $0.waiting && app.remote.requests[$0.id]?.isApproval == false }
        let awayRunning = away.first { !$0.waiting }
        var busy = Set(running.map(\.id)).union(approvals.keys).union(questions).union(away.map { RemoteStore.selection($0.id) })

        var state: State
        if let (agentId, pending) = approvals.min(by: { $0.key < $1.key }), let approval = pending.first {
            let reason = approval.reason?.isEmpty == false ? approval.reason! : String(localized: "工具 \(approval.toolName) 请求越权执行")
            state = State(phase: .approval, sessionId: agentId, title: title(agentId, in: app), others: 0, detail: reason,
                          approval: .init(eventId: approval.id, agentId: agentId), startedAt: .now)
        } else if let session = awayApproval {
            state = remote(session, phase: .approval, in: app)
        } else if let id = questions.first {
            let question = app.control(id, "userQuestions")?["active"].array.first?["questions"].array.first?["question"].string
            state = State(phase: .question, sessionId: id, title: title(id, in: app), others: 0, detail: question, startedAt: .now)
        } else if let session = awayQuestion {
            state = remote(session, phase: .question, in: app)
        } else if let session = running.first {
            let step = held?.sessionId == session.id ? held.map(Self.step(of:)) : nil
            state = State(phase: .running, sessionId: session.id, title: title(session.id, in: app), others: 0,
                          step: step?.text, stepSymbol: step?.symbol, startedAt: .now)
        } else if let session = awayRunning {
            state = remote(session, phase: .running, in: app)
        } else {
            return nil
        }
        busy.remove(state.sessionId)
        state.others = busy.count
        return state
    }

    private static func runningSessions(in app: AppModel) -> [SessionSummary] {
        guard app.connected else { return [] }
        return app.sessions.values.filter { $0.running && !$0.isSubagent }.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The step the session is on, in the words of the line at the foot of its turn in the chat
    /// (`StepKind`), but only its kind: what a command runs or a file is called stays off the lock screen.
    /// Reads the last block only, so streamed text does not change the answer.
    private static func step(of model: SessionModel) -> (text: String, symbol: String?) {
        // The message streaming now, else the turn's last durable one (a tool call it waits on).
        let streaming = !model.live.isEmpty
        let last: AssistantBlock? = streaming ? model.live.last : {
            if case .assistant(_, let blocks, _, _)? = model.items.last { return blocks.last }
            return nil
        }()
        guard case .tool(let call)? = last, !call.finished else { return (StepKind.thinking.running, StepKind.thinking.symbol) }
        let kind = StepKind(tool: call.name)
        // Its arguments still streaming in: the chat says 「准备…」 then.
        return (streaming ? kind.preparing : kind.running, kind.symbol)
    }

    /// A session on a computer: what it asks while it waits, else whose it is (the agent and
    /// the machine). The buttons come with an approval one tap answers.
    private static func remote(_ session: RemoteSession, phase: State.Phase, in app: AppModel) -> State {
        let id = RemoteStore.selection(session.id)
        let request = session.waiting ? app.remote.requests[session.id] : nil
        let place = "\(session.agentTag) · \(app.remote.deviceName(of: session))"
        return State(phase: phase, sessionId: id, title: session.displayTitle, others: 0, detail: request?.summary ?? place,
                     approval: request?.quickAnswers == nil ? nil : request.map { .init(eventId: $0.id, agentId: id) }, startedAt: .now)
    }

    /// Approvals may come from a subagent, which has no title of its own.
    private static func title(_ id: String, in app: AppModel) -> String {
        if let session = app.sessions[id], !session.isSubagent { return app.title(of: id) }
        return String(localized: "子智能体")
    }
}

private extension StepKind {
    /// What the Dynamic Island shows for the step in place of the status dot; nil keeps the dot.
    var symbol: String? {
        switch self {
        case .thinking: nil
        case .read: "doc.text"
        case .readImage: "photo"
        case .write: "square.and.pencil"
        case .search: "magnifyingglass"
        case .edit: "pencil"
        case .commands: "terminal"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .webSearch: "globe"
        case .webFetch: "safari"
        case .subagents: "person.2"
        case .plan: "checklist"
        case .questions: "questionmark.bubble"
        case .tools: "wrench.and.screwdriver"
        }
    }
}
