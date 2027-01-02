import Foundation
import Observation
import SwiftUI

struct Workspace: Identifiable, Hashable {
    let id: String
    var path: String
    var title: String
    var sessionIds: [String]

    init(_ json: JSON) {
        id = json["workspaceId"].string ?? ""
        path = json["path"].string ?? ""
        title = json["title"].string ?? ""
        sessionIds = json["sessionIds"].array.compactMap(\.string)
    }

    /// The first-use workspace keeps its fixed directory name as title; show it in the reader's language.
    var displayTitle: String { title == "default-workspace" ? String(localized: "默认工作区") : title }
}

struct SessionSummary: Identifiable, Hashable {
    let id: String
    var updatedAt: Date
    var running: Bool
    var blank: Bool
    var title: String?
    var cwd: String?
    var isSubagent: Bool
    /// A subagent's direct parent.
    var parentId: String?
    /// The parent's Agent is live (a continuable child can take messages through it).
    var agentAvailable: Bool
    var migrationRequired: Bool
    /// The cached projections the list carries (`subagent`, `agentPreset`…).
    var projections: JSON

    init(_ json: JSON) {
        id = json["sessionId"].string ?? ""
        updatedAt = Date(timeIntervalSince1970: (json["updatedAt"].double ?? 0) / 1000)
        running = json["running"].bool ?? false
        blank = json["blank"].bool ?? false
        title = json["projections"]["values"]["title"]["title"].string ?? json["projections"]["values"]["title"].string
        cwd = json["cwd"].string
        isSubagent = json["origin"].string == "subagent"
        parentId = json["parentSessionId"].string
        agentAvailable = json["agentAvailable"].bool ?? false
        migrationRequired = json["formatStatus"].string == "migration-required"
        projections = json["projections"]["values"]
    }

    var displayTitle: String { title?.isEmpty == false ? title! : String(localized: "新会话") }

    /// A session the engine just made, before the list is read again: blank, as every new one is
    /// (what the web puts in its list at the same moment).
    init(placeholder id: String) {
        self.init(["sessionId": .string(id), "updatedAt": .number(Date().timeIntervalSince1970 * 1000), "blank": true, "agentAvailable": true])
    }
}

/// A shell toast: short text, an optional tone icon and a button on the right (「已归档」「撤销」).
struct Toast: Identifiable, Equatable {
    enum Tone { case plain, success, warning }
    struct Action {
        let label: String
        let perform: () -> Void
    }

    let id = UUID()
    let text: String
    var tone: Tone = .plain
    var actions: [Action] = []
    let duration: Double

    static func == (lhs: Toast, rhs: Toast) -> Bool { lhs.id == rhs.id }
}

/// `workspace/session-active`: archiving waits for the user to stop the listed work.
struct ArchiveRequest: Identifiable {
    let sessionId: String
    let title: String
    /// `[{kind, items?:[{id, label?}]}]` as the Host reported it.
    let activity: [JSON]
    var id: String { sessionId }
}

/// Start a conversation in the main view: after adding a workspace, 创建你的插件…
struct NewSessionRequest: Equatable {
    let token = UUID()
    var workspaceId: String?
    var agentPreset: String?
    /// Placed in the composer, not sent.
    var draft: String?
    /// A question written for the reader (询问 AI): sent as the conversation's first message.
    var prompt: String?
}

/// A rename dialog for a session (the system alert) or a workspace (a sheet).
struct RenameRequest: Identifiable {
    enum Target: Hashable { case session(String), workspace(String) }
    let target: Target
    let initial: String
    var id: Target { target }
}

/// Everything above one conversation: the engine connection, workspaces and
/// their sessions. Views read it from the environment.
@MainActor
@Observable
final class AppModel {
    let client: EngineClient
    let mux: StreamMux
    let cardClock = FishCardClock()
    let account: AccountModel
    /// The Fish Pocket account and credits (the `fish-pocket` model route).
    let fishPocket: FishPocketAccount
    let cordis = CordisModel()
    let moodBindings = MoodBotBindings()
    let heartbeatBindings = HeartbeatBotBindings()
    let fishBindings = FishBotBindings()
    /// Agent sessions on the user's computers, through Agents Anywhere; idle until signed in.
    let remote = RemoteStore.shared
    /// This engine's conversations opened in this run (DSH's own, a Bot's chat, a group's), kept
    /// between visits as remote ones are. A new engine generation starts with none.
    @ObservationIgnored private(set) lazy var localSessions = SessionKeeper<SessionModel>()

    private(set) var workspaces: [Workspace] = []
    private(set) var pinned: [String] = []
    private(set) var archived: Set<String> = []
    @ObservationIgnored private var workspacesRead = false
    private(set) var sessions: [String: SessionSummary] = [:]
    /// `sessions` as the session lists read it (`sessions(in:)`). The lists are rebuilt whole from
    /// it, so it is kept apart: a session starting or stopping reaches it with the next read of the
    /// list (`refreshSessions`), a moment later, not with the status event, which lands among a
    /// turn's first frames as the message just sent settles. Every other change to `sessions` is
    /// followed by `syncListed()`.
    private(set) var listed: [String: SessionSummary] = [:]
    /// Live per-session projections from `session/control` (title, todos, inbox…), read through
    /// `control(_:_:)`. Each value is observed by itself: the Host sends a frame for every event
    /// it commits, a dozen in a turn's first second, and as one dictionary each of them redrew
    /// every view that reads any session's projection (the list, the conversation, the composer).
    @ObservationIgnored private var controlValues: [String: [String: Tracked<JSON?>]] = [:]
    /// Tool calls waiting for permission, by session (agent) id.
    private(set) var approvals: [String: [PendingApproval]] = [:]
    /// `user-questions/request` waterfalls this client holds, by session id: while one
    /// is open the answer goes back through `$events` (`userQuestions/answer` only takes
    /// a question that has already continued; plan review only ever arrives here).
    private(set) var questionRequests: [String: [QuestionRequest]] = [:]
    var lastError: String?
    /// The single shell toast (S-128): a newer one replaces the current one.
    private(set) var toast: Toast?
    /// Raised each time an ask for a Star or a share is due.
    private(set) var supportMoment = 0
    /// Shell dialogs the root view presents.
    var archiveRequest: ArchiveRequest?
    var renameRequest: RenameRequest?
    var newSessionRequest: NewSessionRequest?
    /// New conversations on their way (`MainView.newConversation`), from the tap until the page
    /// shows or it fails: the 新会话 buttons turn into a spinner meanwhile, so a busy engine is not
    /// a tap that seemed to do nothing.
    var sessionStarts = 0
    var startingSession: Bool { sessionStarts > 0 }
    /// Start a session on a computer (the root view presents the sheet).
    var remoteSessionRequest: RemoteSessionTarget?
    /// Open the remote-control page: sign in, or the account's computers (the root view consumes it).
    var remoteRequest: UUID?
    /// Composer text waiting for a session to show it (appended to any draft there).
    var pendingDrafts: [String: String] = [:]
    /// A written question waiting for a session's composer to show it (询问 AI).
    var pendingPrompts: [String: String] = [:]
    /// Deliveries from the share extension, in the order they reached each composer.
    private(set) var pendingShares: [String: [SharedDraft]] = [:]

    func enqueueShare(_ draft: SharedDraft, for sessionId: String) {
        pendingShares[sessionId, default: []].append(draft)
    }

    /// Take the live queue once, even when more than one window shows this session.
    func takeShares(for sessionId: String) -> [SharedDraft] {
        pendingShares.removeValue(forKey: sessionId) ?? []
    }
    /// Sessions whose composer takes the keyboard when it appears (`fishpocket://new`).
    var pendingFocus: Set<String> = []
    /// A session to open in the main view (set through `open(session:)`; the root view consumes it).
    var openRequest: (id: String, token: UUID)?
    /// Open the plugin store (the root view consumes it).
    var pluginStoreRequest: UUID?
    /// Open the engine's web version, where plugin interfaces live (the root view consumes it).
    var webRequest: UUID?
    /// Open 模型设置, the sidebar's row before iOS 18 on iPad (the root view consumes it).
    var modelSettingsRequest: UUID?
    /// Open the connectors (the root view consumes it).
    var connectorsRequest: UUID?
    /// Open 操控手机, the iCTRL switch (the root view consumes it).
    var phoneControlRequest: UUID?
    /// Open the 快捷指令 guide, the sidebar's row before iOS 18 on iPad (the root view consumes it).
    var shortcutsRequest: UUID?
    /// The drawer's 我的应用 row: the shell opens the page.
    var miniAppsRequest: UUID?
    /// The drawer's 活动 row: the shell opens the page.
    var todoRequest: UUID?
    /// A credential step to open (set through `requestCredentials`; the root view consumes it).
    var credentialRequest: (step: CredentialStep, token: UUID)?
    /// The session in the main view, kept by the root view (unread completions skip it).
    var currentSession: String? { didSet { if let currentSession { completionUnread.remove(currentSession) } } }
    /// Sessions whose turn finished while they were not open (the web's completion reminder).
    private(set) var completionUnread: Set<String> = []
    /// Projections read on demand, for sessions `session/control` does not carry (nested subagents).
    private(set) var projectionCache: [String: JSON] = [:]
    /// `schedule/catalog`: every Session's tasks, re-read on `schedule/changed` and each connection.
    private(set) var scheduleCatalog: [JSON] = []
    /// How many tasks the automation page lists, ended ones included; nil before the first read.
    private(set) var scheduleCount: Int?
    /// Every session's running or stopping background jobs (`followJobs`).
    private(set) var liveJobs: [JobRow] = []
    /// `$events` is up (a `ready` arrived and the stream has not ended).
    private(set) var connected = false
    /// Bumped on every `ready`: a new connection generation, after which every
    /// view re-reads its baseline (emits missed while offline are not replayed).
    private(set) var generation = 0
    /// Count of `emit`s seen per event name; read through `revision(_:)`. One observed value
    /// per name, so that an event redraws only the views waiting on it.
    @ObservationIgnored private var eventCounts: [String: Tracked<Int>] = [:]

    @ObservationIgnored private var workspaceTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// The one full read of the list out now (`refreshSessions`); a caller that comes while it is
    /// out waits for it and one more read after.
    @ObservationIgnored private var listRead: Task<Void, Never>?
    @ObservationIgnored private var listRereadPending = false
    /// Every change made to `sessions` while a full read is out, laid over its answer: a read that
    /// left before an event or a session made here cannot undo it (the web's list mutations).
    @ObservationIgnored private var changesDuringRead: [ListChange]?
    @ObservationIgnored private var listSyncTask: Task<Void, Never>?
    /// Sessions a status event named that the list did not have: read once for each, not per event.
    @ObservationIgnored private var unknownAsked: Set<String> = []
    @ObservationIgnored private var retryDelay: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var controlTask: Task<Void, Never>?
    @ObservationIgnored private var scheduleTask: Task<Void, Never>?
    @ObservationIgnored private var jobsTask: Task<Void, Never>?
    /// The idle jobs relying on this engine, even when no conversation is running.
    @ObservationIgnored private var keepAliveSources: (chatAppIds: [String], heartbeat: Bool) = ([], false)
    @ObservationIgnored private var eventsClientId: String?
    /// `api-session/status` from `$events`: the live running flag, which wins over
    /// `session/list` (that one can read idle while a tool call runs).
    @ObservationIgnored private var runningStatus: [String: Bool] = [:]
    @ObservationIgnored private var sendingReplies = Set<String>()
    var idleForMigration: Bool {
        !runningStatus.values.contains(true) && !sessions.values.contains(where: \.running) &&
            approvals.isEmpty && questionRequests.isEmpty
    }
    @ObservationIgnored private var listeners: [UUID: (String, [JSON]) -> Void] = [:]
    /// Subagent children by parent, rebuilt with the list; rows ask per redraw.
    @ObservationIgnored private(set) var childSessions: [String: [String]] = [:]

    init(launchURL: URL) {
        client = EngineClient(launchURL: launchURL)
        mux = StreamMux(client: client)
        account = AccountModel(client: client, mux: mux)
        fishPocket = FishPocketAccount(engine: client)
        cordis.attach(self)
        DeepSeekSpeech.client = client
        ReadAloud.shared.onError = { [weak self] message in self?.showToast(message, tone: .warning) }
        ReadAloud.shared.ownerFor = { [weak self] session in
            session.flatMap { self?.botTeam.botOwning($0) }.map { .bot($0.id) } ?? session.map(VoiceOwner.session)
        }
        VoiceMessagePlayer.shared.onError = { [weak self] message in self?.showToast(message, tone: .warning) }
        VolcSpeech.shared.onRuntimeKeyRefused = { [weak self] in
            Task { await self?.fishPocket.repairRuntimeKey() }
        }
        fishPocket.onRuntimeKeyChange = { [weak self] in
            guard let self else { return }
            Task { await FishPocketImageGen.sync(in: self.settings) }
        }
    }

    // The previous window can still hold this model while its replacement
    // connects. Cancellation alone cannot revoke a frame already on the actor.
    @ObservationIgnored private(set) var isRetired = false
    var backgroundKeeper: BackgroundKeeper? { isRetired ? nil : .shared }

    func retire() {
        guard !isRetired else { return }
        isRetired = true
        retryDelay?.cancel()
        heartbeatBindings.invalidate()
        fishBindings.invalidate()
        moodBindings.invalidate()
        for task in [eventsTask, controlTask, workspaceTask, scheduleTask, jobsTask,
                     refreshTask, listSyncTask, listRead] { task?.cancel() }
        if eventsTask != nil { BackgroundKeeper.shared.invalidateTurnOutcomes() }
        if controlTask != nil {
            LiveActivityController.shared.detach(self)
            account.stopFollowing()
            botTeam.stopFollowing()
            localSessions.clear()
        }
    }

    func connect() async {
        guard !isRetired else { return }
        do {
            try await client.authenticate()
            guard !isRetired else { return }
            _ = try? await client.call("workspace/initializeDefault")
            guard !isRetired else { return }
            // The list is read whole once the engine's events reach here and kept by them after, as
            // the web keeps it: read before, what changed until the stream opened would be missed.
            followRemoteEvents()
            followWorkspaces()
            let ready = ContinuousClock.now + .seconds(3)
            while !connected, !isRetired, !Task.isCancelled, ContinuousClock.now < ready {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard !isRetired else { return }
            await refreshSessions()
            guard !isRetired else { return }
            await reloadTheme()
            guard !isRetired else { return }
            followControl()
            followScheduleCatalog()
            followJobs()
            account.follow()
            Task {
                guard !isRetired else { return }
                await fishPocket.start()
                guard !isRetired else { return }
                await FishPocketImageGen.sync(in: settings)
            }
            botTeam.start()
            Task { await self.plugins.refresh(revision: self.revision("plugin-manager/changed")) }
            followKeepAliveSources()
            VoiceMessageSync.shared.attach(self)
            ConnectorsSync.shared.attach(self)
            // Off screen the list keeps following the engine's events; the keeper only needs to
            // hear what is running now and then.
            backgroundKeeper?.attach { [weak self] in self?.reportRunning() }
            LiveActivityController.shared.attach(self)
            WidgetSnapshotWriter.shared.attach(self)
            ShareTargetsWriter.shared.attach(self)
            RemotePresence.shared.attach(self)
            WatchLink.shared.attach(self)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Sessions of one workspace (nil: those in no workspace), as the web sidebar
    /// derives them: subagents and blank ones never, archived only
    /// when asked; pinned first, then most recently updated.
    func sessions(in workspace: Workspace?, includeArchived: Bool = false) -> [SessionSummary] {
        let members: [SessionSummary]
        if let workspace {
            members = workspace.sessionIds.compactMap { listed[$0] }
        } else {
            let grouped = Set(workspaces.flatMap(\.sessionIds))
            members = listed.values.filter { !grouped.contains($0.id) }
        }
        // The Bot team's sessions (its Bots' chats, the groups and their members' hidden
        // sessions) live on the Bot pages.
        let team = botTeam.teamSessionIds
        let hiddenEngines = heartbeatBindings.hiddenEngineSessionIds.union(heartbeatBindings.hiddenFishSessionIds)
            .union(RecoveryRoster.internalAtBoot)
        return members
            .filter { includeArchived || !archived.contains($0.id) }
            .filter { !$0.isSubagent && !$0.blank && !team.contains($0.id) && !hiddenEngines.contains($0.id) }
            .filter { $0.projections["agentPreset"]["presetId"].string != "heartbeat" && presetId(of: $0.id) != "heartbeat" }
            .sorted { lhs, rhs in
                let lp = pinned.firstIndex(of: lhs.id), rp = pinned.firstIndex(of: rhs.id)
                if (lp != nil) != (rp != nil) { return lp != nil }
                if let lp, let rp { return lp < rp }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    func title(of id: String) -> String {
        if let title = control(id, "title")?.string, !title.isEmpty { return title }
        return sessions[id]?.displayTitle ?? String(localized: "新会话")
    }

    func isPinned(_ id: String) -> Bool { pinned.contains(id) }

    /// A completion reminder read elsewhere than the main view (the Bot pages).
    /// Only a real change is written: a write tells every reader of the set, changed or not.
    func clearUnread(_ id: String) {
        if completionUnread.contains(id) { completionUnread.remove(id) }
    }

    /// The reader's own mark that a conversation still needs a look.
    func markUnread(_ id: String) {
        if !completionUnread.contains(id) { completionUnread.insert(id) }
    }

    /// Waiting on the user: a tool approval or an open question.
    func isWaiting(_ id: String) -> Bool {
        !(approvals[id] ?? []).isEmpty || !(questionRequests[id] ?? []).isEmpty || control(id, "userQuestions")?["active"].array.isEmpty == false
    }

    /// When what is animating into a conversation (a message just sent, a Bot's reply) is in place.
    @ObservationIgnored private var arrivalEnds: ContinuousClock.Instant?

    /// A message was sent and shows already (`PendingSubmission.showsBubble`): its bubble is rising.
    func bubbleRises() { arrives(for: .milliseconds(350)) }

    /// A Bot's reply, held back while it was written, fades into its chat (`AssistantTurnView`):
    /// the length of that animation and a little more, for it to settle.
    func replyArrives() { arrives(for: .milliseconds(350)) }

    private func arrives(for duration: Duration) {
        let end = ContinuousClock.now + duration
        if arrivalEnds.map({ $0 < end }) ?? true { arrivalEnds = end }
    }

    /// Returns once that is in place. The engine answers a send within the bubble's rise, and ends a
    /// turn as the reply fades in, with a burst of frames (the session's events, a projection for each,
    /// its status, the Bots' state), and every one of them redraws most of the app: the animation would
    /// stall on each. The streams wait here before a frame.
    func arrivalLanded() async {
        guard let arrivalEnds, arrivalEnds > .now else { return }
        try? await Task.sleep(until: arrivalEnds, clock: .continuous)
    }

    /// The live value of one projection key of a session; nil until the Host has sent it.
    func control(_ id: String, _ key: String) -> JSON? {
        if let held = controlValues[id]?[key] { return held.value }
        // Read before the Host sent it: the reader waits on this value, not on the others.
        let held = Tracked<JSON?>(nil)
        controlValues[id, default: [:]][key] = held
        return held.value
    }

    private func setControl(_ id: String, _ key: String, _ value: JSON?, live: Bool = false) {
        if let held = controlValues[id]?[key] { held.value = value } else { controlValues[id, default: [:]][key] = Tracked(value) }
        if key == "fireflyTurnOutcome" {
            backgroundKeeper?.updateTurnOutcome(session: id, outcome: TurnOutcome(value), live: live)
        }
    }

    private func eventCount(_ event: String) -> Tracked<Int> {
        if let held = eventCounts[event] { return held }
        let held = Tracked(0)
        eventCounts[event] = held
        return held
    }

    /// Changes whenever any of `events` is emitted or the connection is re-established:
    /// `.task(id: app.revision("schedule/changed")) { reload() }` re-reads on both.
    func revision(_ events: String...) -> Int {
        events.reduce(generation * 100_000) { $0 + eventCount($1).value }
    }

    /// Every `emit` from `$events`, for views that need the arguments (install logs…).
    /// Keep the token and pass it to `removeListener` when done.
    func addListener(_ handler: @escaping (String, [JSON]) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = handler
        return id
    }

    func removeListener(_ id: UUID) { listeners[id] = nil }

    /// Show a toast; `action` adds a button (Undo…) that runs and dismisses it.
    func showToast(_ text: String, action: String? = nil, duration: Double? = nil, perform: (() -> Void)? = nil) {
        let actions = action.map { [Toast.Action(label: $0, perform: perform ?? {})] } ?? []
        showToast(text, tone: .plain, actions: actions, duration: duration)
    }

    /// 4 s, 6 s with a button; a button always gets at least 5 s to be reached.
    func showToast(_ text: String, tone: Toast.Tone, actions: [Toast.Action] = [], duration: Double? = nil) {
        let hold = duration ?? (actions.isEmpty ? 4 : 6)
        toast = Toast(text: text, tone: tone, actions: actions, duration: actions.isEmpty ? hold : max(hold, 5))
    }

    func dismissToast(_ id: UUID) { if toast?.id == id { toast = nil } }

    /// A turn finished well; `MainView` decides whether this is the moment to ask (`SupportPrompt`).
    func noteCompletedTurn() {
        if SupportPrompt.noteCompletedTurn() { supportMoment += 1 }
    }

    func workspace(of sessionId: String) -> Workspace? { workspaces.first { $0.sessionIds.contains(sessionId) } }
    func isArchived(_ id: String) -> Bool { archived.contains(id) }

    func reloadTheme() async {
        guard let value = try? await client.call("settings/describe"), !isRetired else { return }
        let theme = value["namespaces"].array.first { $0["ns"].string == "ui-theme" }
        UserDefaults.standard.set(theme?["value"]["preference"].string ?? "system", forKey: ThemePreference.key)
    }

    // MARK: Session list

    /// The list is read whole on connecting (and on reconnecting, or when a page asks), and between
    /// reads kept by the engine's events and by what this client does, change by change, as the web
    /// keeps it (`dsh-api-session-controller`'s session manager): reading it again after every turn
    /// read every session's file each time, on the engine's one thread, and held up whatever came next.
    func refreshSessions() async {
        guard !isRetired else { return }
        if let listRead {
            listRereadPending = true
            await listRead.value
            return
        }
        let task = Task {
            repeat {
                listRereadPending = false
                await readSessionList()
            } while listRereadPending && !isRetired
        }
        listRead = task
        await task.value
        listRead = nil
    }

    private func readSessionList() async {
        changesDuringRead = []
        defer { changesDuringRead = nil }
        do {
            let value = try await client.call("session/list", ["_request": [:]])
            guard !isRetired else { return }
            var next: [String: SessionSummary] = [:]
            for item in value["items"].array {
                var summary = SessionSummary(item)
                if let running = runningStatus[summary.id] { summary.running = running }
                next[summary.id] = summary
            }
            for change in changesDuringRead ?? [] { change.apply(to: &next) }
            for (id, summary) in next {
                if let old = sessions[id] { observeRunning(id, from: old.running, to: summary.running) }
            }
            // Only mutate observed properties when values actually changed; Swift's @Observable
            // notifies subscribers on every write, even when old == new.
            let nextUnread = completionUnread.intersection(next.keys)
            if completionUnread != nextUnread { completionUnread = nextUnread }
            if sessions != next { sessions = next }
            sessionsChanged()
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            showToast(error.localizedDescription, tone: .warning)
        }
        guard !isRetired else { return }
        listSyncTask?.cancel()
        syncListed()
        await loadMissingTitles()
    }

    /// One change to the list, from an engine event or from this client.
    fileprivate enum ListChange {
        /// `api-session/added`: the engine's summary of a session it attached (a new one, one
        /// opened, its Agent coming or going).
        case upsert(SessionSummary)
        /// A session this client just made, before the engine says more of it.
        case placeholder(SessionSummary)
        case detach(String, inWorkspace: Bool)
        case status(String, running: Bool, agentAvailable: Bool)
        /// A message from the person (`api-session/activity`): the list's order follows these.
        case activity(String, Date)
        /// Sent to, or found to be past blank: it shows in the list from now on.
        case engaged(String)
        case title(String, String)

        var sessionId: String {
            switch self {
            case .upsert(let summary), .placeholder(let summary): summary.id
            case .detach(let id, _), .status(let id, _, _), .activity(let id, _), .engaged(let id), .title(let id, _): id
            }
        }

        /// The web's `applyMutation`.
        func apply(to list: inout [String: SessionSummary]) {
            switch self {
            case .upsert(let summary), .placeholder(let summary):
                guard var existing = list[summary.id] else {
                    list[summary.id] = summary
                    return
                }
                // Blank only lowers: a late `added` from before the first send never hides the row again.
                existing.blank = existing.blank && summary.blank
                if case .upsert = self {
                    existing.agentAvailable = summary.agentAvailable
                    existing.running = summary.running
                    existing.migrationRequired = summary.migrationRequired
                    if summary.title?.isEmpty == false { existing.title = summary.title }
                    if !summary.projections.isNull { existing.projections = summary.projections }
                }
                if existing.cwd == nil { existing.cwd = summary.cwd }
                if existing.parentId == nil { existing.parentId = summary.parentId }
                if !existing.isSubagent { existing.isSubagent = summary.isSubagent }
                list[summary.id] = existing
            case .detach(let id, let inWorkspace):
                // Replay against the in-flight list too: the event can arrive
                // before the very first summary for a child or workspace row.
                if inWorkspace || list[id]?.isSubagent == true {
                    list[id]?.running = false
                    list[id]?.agentAvailable = false
                } else {
                    list[id] = nil
                }
            case .status(let id, let running, let agentAvailable):
                guard var summary = list[id] else { return }
                summary.running = running
                summary.agentAvailable = agentAvailable
                // Running shows the row; it does not make it durable history.
                if running { summary.blank = false }
                list[id] = summary
            case .activity(let id, let time):
                if let summary = list[id], time > summary.updatedAt { list[id]?.updatedAt = time }
            case .engaged(let id):
                if list[id]?.blank == true { list[id]?.blank = false }
            case .title(let id, let title):
                list[id]?.title = title
            }
        }
    }

    /// Apply one change now, and keep it for the full read that is out, if one is.
    private func record(_ change: ListChange) {
        changesDuringRead?.append(change)
        var next = sessions
        change.apply(to: &next)
        guard next != sessions else { return }
        let id = change.sessionId
        if let old = sessions[id]?.running, let running = next[id]?.running, old != running {
            observeRunning(id, from: old, to: running)
        }
        if next[id] == nil { completionUnread.remove(id) }
        sessions = next
        sessionsChanged()
    }

    /// What is derived from `sessions` whenever it changes.
    private func sessionsChanged() {
        let children = Dictionary(grouping: sessions.values.filter { $0.isSubagent && $0.parentId != nil }, by: { $0.parentId ?? "" })
            .mapValues { $0.sorted { $0.updatedAt < $1.updatedAt }.map(\.id) }
        if children != childSessions { childSessions = children }
        reportRunning()
    }

    /// The lists hear of an event's change a moment later, once what is animating into the open
    /// conversation is in place: a session starting or stopping lands among a turn's first frames.
    private func scheduleListSync() {
        listSyncTask?.cancel()
        listSyncTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            await arrivalLanded()
            guard !Task.isCancelled else { return }
            syncListed()
        }
    }

    private func syncListed() {
        // Never flash archived sessions before the workspace baseline arrives.
        guard workspacesRead else { return }
        if listed != sessions { listed = sessions }
    }

    // MARK: List changes from the engine and from this client

    private func handleListEvent(_ event: String, _ args: [JSON]) {
        switch event {
        case "api-session/added":
            guard let summary = args.first, !summary.isNull, summary["sessionId"].string != nil else { return }
            var added = SessionSummary(summary)
            if let running = runningStatus[added.id] { added.running = running }
            record(.upsert(added))
        case "api-session/removed":
            guard let id = args.first?.string else { return }
            // A detached Agent no longer owns a live status. Neither a stale
            // true nor a stale false may override the next attachment.
            runningStatus[id] = nil
            unknownAsked.remove(id)
            record(.detach(id, inWorkspace: workspaces.contains { $0.sessionIds.contains(id) }))
        case "api-session/activity":
            guard let id = args.first?.string, let time = args.dropFirst().first?.double else { return }
            record(.activity(id, Date(timeIntervalSince1970: time / 1000)))
        default:
            return
        }
        scheduleListSync()
    }

    /// The first message went out from here: the row shows before the engine says so.
    func noteEngaged(_ id: String) {
        guard sessions[id]?.blank == true else { return }
        record(.engaged(id))
        scheduleListSync()
    }

    /// A session this client made (`session/create`, `session/fork`), in the list at once.
    func notePlaceholder(_ id: String, cwd: String? = nil, title: String? = nil) {
        guard !id.isEmpty else { return }
        var summary = SessionSummary(placeholder: id)
        summary.cwd = cwd
        record(.placeholder(summary))
        if let title { record(.title(id, title)) }
        syncListed()
    }

    /// `session/rename` succeeded: the title it settled on, without reading the list again.
    func noteRenamed(_ id: String, to title: String) {
        record(.title(id, title))
        setControl(id, "title", .string(title))
        syncListed()
    }

    /// `sessionListMetadata` from a session's projections says whether it is past blank; the list's
    /// own flag can be stale (the web lets the projection win the same way).
    private func noteListMetadata(_ id: String, _ metadata: JSON?) {
        guard let metadata, metadata["blank"].bool == false, sessions[id]?.blank == true else { return }
        record(.engaged(id))
        scheduleListSync()
    }

    /// Read one session's projections; no Agent is resumed.
    @discardableResult
    func refreshProjections(of id: String) async -> Bool {
        guard let value = try? await client.call("session/projections", ["request": ["sessionId": .string(id)]]) else { return false }
        let next = value["values"]
        if projectionCache[id] != next { projectionCache[id] = next }
        return true
    }

    /// A turn that ends while its session is not open leaves a completion reminder (`ui-session`).
    /// A Bot's chat or a group on screen is open too: beside the Bot list, the reminder would
    /// show on the row of the chat being read.
    private func observeRunning(_ id: String, from old: Bool, to running: Bool) {
        if running {
            if completionUnread.contains(id) { completionUnread.remove(id) }
        } else if old && id != currentSession && id != botTeam.visibleSession {
            if !completionUnread.contains(id) { completionUnread.insert(id) }
        }
    }

    /// One shared `schedule/catalog` read for the drawer and settings counts, the row clock
    /// marks and the header reminder button; re-read on `schedule/changed` and on every connection.
    private func followScheduleCatalog() {
        scheduleTask?.cancel()
        scheduleTask = Task {
            var seen = -1
            while !Task.isCancelled {
                let revision = revision("schedule/changed")
                if revision != seen {
                    if let value = try? await client.call("schedule/catalog") {
                        seen = revision
                        let nextCatalog = value.array
                        if scheduleCatalog != nextCatalog { scheduleCatalog = nextCatalog }
                        if scheduleCount != nextCatalog.count { scheduleCount = nextCatalog.count }
                        reportRunning()
                    } else {
                        try? await Task.sleep(for: .seconds(5))
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Every session's live background jobs (`/api/ios-jobs`, engine/plugins/ios-jobs): the
    /// engine answers when the set changes, so this loop hears a dev server start or stop
    /// even in a session nobody has open.
    private func followJobs() {
        jobsTask?.cancel()
        jobsTask = Task {
            var revision: Int?
            while !Task.isCancelled {
                var components = URLComponents(url: client.origin.appendingPathComponent("api/ios-jobs"), resolvingAgainstBaseURL: false)!
                if let revision { components.queryItems = [URLQueryItem(name: "after", value: String(revision))] }
                var request = client.request(components.url!)
                request.timeoutInterval = 60
                do {
                    let (data, _) = try await client.session.data(for: request)
                    let value = try JSONDecoder().decode(JSON.self, from: data)
                    revision = value["revision"].int
                    let jobs = value["jobs"].array.map(JobRow.init)
                    if jobs != liveJobs {
                        liveJobs = jobs
                        reportRunning()
                    }
                } catch {
                    if Task.isCancelled { return }
                    revision = nil
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
    }

    /// A chat app connected, switched off or removed (Bot settings → 聊天软件) changes what keeps
    /// the app alive; the Bot team's state is followed for it.
    private func followKeepAliveSources() {
        guard !isRetired else { return }
        let sources = withObservationTracking {
            (chatAppIds: chatAppLinks.map(\.id), heartbeat: hasHeartbeatDelivery)
        } onChange: { [weak self] in
            Task { @MainActor in self?.followKeepAliveSources() }
        }
        guard sources != keepAliveSources else { return }
        keepAliveSources = sources
        reportRunning()
    }

    /// The work the 活动 tab lists changed: the background keeper hears it (BackgroundWork.swift).
    private func reportRunning() {
        guard let backgroundKeeper else { return }
        let running = sessions.values.filter(\.running)
        // 我的应用: an app the agent changed is published once its turn is over.
        let busy = !running.isEmpty
        if busy || !liveJobs.isEmpty { MigrationManager.shared.interrupt() }
        if MiniAppPublisher.agentBusy != busy {
            MiniAppPublisher.agentBusy = busy
            if !busy { MiniAppStore.shared.refresh() }
        }
        backgroundKeeper.update(running: runningWork.map(\.title), sessions: Set(running.map(\.id)), keepAlive: keepsAppAlive)
    }

    /// Rows without cached projections carry no title; read them once (no agent is resumed).
    private func loadMissingTitles() async {
        let missing = sessions.values.filter { $0.title == nil && !$0.blank && !$0.isSubagent && control($0.id, "title") == nil }.map(\.id)
        guard !missing.isEmpty else { return }
        let client = self.client
        let titles = await withTaskGroup(of: (String, String?).self) { group in
            for id in missing {
                group.addTask {
                    let value = try? await client.call("session/projections", ["request": ["sessionId": .string(id)]])
                    return (id, value?["values"]["title"].string)
                }
            }
            var result: [String: String] = [:]
            for await (id, title) in group { if let title { result[id] = title } }
            return result
        }
        for (id, title) in titles { sessions[id]?.title = title }
        syncListed()
    }

    /// A full read soon, for a session the events named that the list does not have; requests in a
    /// burst share one.
    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            await arrivalLanded()
            guard !Task.isCancelled else { return }
            await refreshSessions()
        }
    }

    private func followWorkspaces() {
        workspaceTask?.cancel()
        workspaceTask = Task {
            while !Task.isCancelled {
                do {
                    for try await frame in mux.open("workspace/follow", [:]) {
                        guard !Task.isCancelled, !isRetired else { return }
                        apply(frame)
                    }
                } catch {
                    if Task.isCancelled { return }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func apply(_ frame: JSON) {
        switch frame["type"].string {
        case "baseline", "replace":
            let nextWorkspaces = frame["value"]["items"].array.map(Workspace.init)
            if workspaces != nextWorkspaces { workspaces = nextWorkspaces }
            let before = archived
            let nextArchived = Set(frame["value"]["archivedSessionIds"].array.compactMap(\.string))
            if archived != nextArchived { archived = nextArchived }
            BrowserModel.releasePages(of: nextArchived.subtracting(before))
            let nextPinned = frame["value"]["pinnedSessionIds"].array.compactMap(\.string)
            if pinned != nextPinned { pinned = nextPinned }
            if !workspacesRead {
                workspacesRead = true
                syncListed()
            }
        case "upsert":
            let workspace = Workspace(frame["workspace"])
            if let index = workspaces.firstIndex(where: { $0.id == workspace.id }) {
                if workspaces[index] != workspace { workspaces[index] = workspace }
            } else {
                workspaces.append(workspace)
            }
        case "remove":
            let target = frame["workspaceId"].string
            if workspaces.contains(where: { $0.id == target }) { workspaces.removeAll { $0.id == target } }
        case "order":
            let order = frame["workspaceIds"].array.compactMap(\.string)
            let sorted = workspaces.sorted { (order.firstIndex(of: $0.id) ?? .max) < (order.firstIndex(of: $1.id) ?? .max) }
            if workspaces != sorted { workspaces = sorted }
        case "archived":
            let before = archived
            let nextArchived = Set(frame["archivedSessionIds"].array.compactMap(\.string))
            if archived != nextArchived { archived = nextArchived }
            // Wherever it was archived from (here, the web, an agent), its browser lets its pages go.
            BrowserModel.releasePages(of: nextArchived.subtracting(before))
        case "pinned":
            let nextPinned = frame["pinnedSessionIds"].array.compactMap(\.string)
            if pinned != nextPinned { pinned = nextPinned }
        default:
            break
        }
    }

    /// Per-session projections for every visible session: a baseline, then the keys each event changed.
    private func followControl() {
        controlTask?.cancel()
        backgroundKeeper?.invalidateTurnOutcomes()
        controlTask = Task {
            while !Task.isCancelled {
                do {
                    for try await frame in mux.open("session/control", [:]) {
                        await arrivalLanded()
                        guard !Task.isCancelled, !isRetired else { return }
                        switch frame["type"].string {
                        case "baseline":
                            let projections = frame["value"]["projections"].object.mapValues { $0["values"].object }
                            // What the baseline no longer has goes back to unknown.
                            for (id, held) in controlValues {
                                for key in held.keys where projections[id]?[key] == nil { setControl(id, key, nil) }
                            }
                            for (id, values) in projections {
                                for (key, value) in values { setControl(id, key, value) }
                                noteListMetadata(id, values["sessionListMetadata"])
                            }
                        case "projection":
                            // One frame per committed event, with every key it changed: `changes: [{key, val}]`.
                            if let id = frame["sessionId"].string {
                                for change in frame["changes"].array {
                                    guard let key = change["key"].string else { continue }
                                    setControl(id, key, change["val"], live: true)
                                    if key == "sessionListMetadata" { noteListMetadata(id, change["val"]) }
                                }
                            }
                        default:
                            break
                        }
                    }
                } catch {
                    if Task.isCancelled { return }
                }
                guard !Task.isCancelled, !isRetired else { return }
                backgroundKeeper?.invalidateTurnOutcomes()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func resumeEngineConnection() {
        guard !isRetired else { return }
        retryDelay?.cancel()
        mux.checkConnection()
    }

    // MARK: Host → client interactions

    /// The engine asks connected clients to answer interactions (tool approval…)
    /// over `$events`; an interaction this client does not handle is passed on.
    private func followRemoteEvents() {
        eventsTask?.cancel()
        eventsTask = Task {
            var attempt = 0
            while !Task.isCancelled {
                do {
                    for try await frame in mux.open("$events", [:]) {
                        if frame["type"].string == "ready" { attempt = 0 }
                        await arrivalLanded()
                        guard !Task.isCancelled, !isRetired else { return }
                        await handleRemoteEvent(frame)
                    }
                } catch {
                    guard !Task.isCancelled, !isRetired else { return }
                    if NodeEngine.needsListenerCheck(error, failures: attempt + 1),
                       EngineConnection.shared.app === self {
                        NodeEngine.shared.checkListener()
                    }
                }
                guard !Task.isCancelled, !isRetired else { return }
                eventsClientId = nil
                if connected { LaunchTrace.log("engine connection lost") }
                connected = false
                MigrationManager.shared.interrupt()
                backgroundKeeper?.markContinuedOutcomeUncertain()
                approvals = [:]
                sendingReplies.removeAll()
                questionRequests = [:]
                unknownAsked.removeAll()
                runningStatus = [:]
                // The web client's backoff: caps 0.5, 1, 2, 4, 8, 10 s, 50–100 % jitter.
                let cap = min(10, 0.5 * pow(2, Double(attempt)))
                attempt += 1
                let delay = Task<Void, Never> { try? await Task.sleep(for: .seconds(cap * Double.random(in: 0.5...1))) }
                retryDelay = delay
                await delay.value
                retryDelay = nil
            }
        }
    }

    func handleRemoteEvent(_ frame: JSON) async {
        guard !isRetired else { return }
        switch frame["type"].string {
        case "ready":
            let reconnect = eventsClientId == nil && generation > 0
            eventsClientId = frame["clientId"].string
            LaunchTrace.log("engine connected\(reconnect ? " again" : "")")
            connected = true
            sendingReplies.removeAll()
            generation += 1
            cardClock.configure(window: nil)
            // Read before any page asks: a conversation opened now names its model in its first frame.
            Task { await ModelCatalog.shared.load(app: self) }
            if reconnect { await refreshSessions() }
            guard !Task.isCancelled, !isRetired else { return }
            await cordis.refresh(app: self)
        case "waterfall":
            guard let eventId = frame["eventId"].string else { return }
            let agentId = frame["agentId"].string ?? ""
            if frame["event"].string == "approval/request" {
                let request = frame["request"]
                let pending = PendingApproval(
                    id: eventId,
                    toolName: request["toolName"].string ?? "tool",
                    callId: request["callId"].string,
                    reason: localized(request["displayReason"]) ?? request["reason"].string
                )
                approvals[agentId, default: []].append(pending)
            } else if frame["event"].string == "user-questions/request" {
                questionRequests[agentId, default: []].append(QuestionRequest(eventId: eventId, request: frame["request"]))
            } else {
                await respond(eventId, outcome: ["kind": "next"])
            }
        case "emit" where frame["event"].string == "api-session/status":
            eventCount("api-session/status").value += 1
            let args = frame["args"].array
            guard let id = args.first?.string, let running = args.dropFirst().first?.bool else { return }
            runningStatus[id] = running
            if running { MigrationManager.shared.interrupt() }
            if sessions[id] != nil {
                record(.status(id, running: running, agentAvailable: true))
                // The lists hear of it a moment later (`listed`).
                scheduleListSync()
            } else if unknownAsked.insert(id).inserted {
                scheduleRefresh()
            }
        case "emit" where frame["event"].string?.hasPrefix("api-session/") == true:
            let event = frame["event"].string ?? ""
            eventCount(event).value += 1
            let args = frame["args"].array
            handleListEvent(event, args)
            for listener in listeners.values { listener(event, args) }
        case "emit" where frame["event"].string?.hasPrefix("deepseek-account/") == true:
            account.handle(event: frame["event"].string ?? "")
        case "emit":
            let event = frame["event"].string ?? ""
            eventCount(event).value += 1
            let args = frame["args"].array
            for listener in listeners.values { listener(event, args) }
        case "cancel":
            guard let eventId = frame["eventId"].string else { return }
            for key in approvals.keys { removeApproval(eventId, session: key) }
            for key in questionRequests.keys { removeQuestion(eventId, session: key) }
        default:
            break
        }
    }

    // An empty bucket must not keep backup and restore busy until reconnect.
    private func removeApproval(_ id: String, session: String) {
        guard var held = approvals[session], held.contains(where: { $0.id == id }) else { return }
        held.removeAll { $0.id == id }
        approvals[session] = held.isEmpty ? nil : held
    }

    private func removeQuestion(_ id: String, session: String) {
        guard var held = questionRequests[session], held.contains(where: { $0.eventId == id }) else { return }
        held.removeAll { $0.eventId == id }
        questionRequests[session] = held.isEmpty ? nil : held
    }

    /// Keep the request until the host acknowledges or cancels it. The same
    /// approval may be visible on the phone, the watch and a Live Activity.
    func answerApproval(_ approval: PendingApproval, session: String, allow: Bool) async {
        guard !isRetired, approvals[session]?.contains(approval) == true,
              sendingReplies.insert(approval.id).inserted else { return }
        let owner = generation
        defer { if generation == owner { sendingReplies.remove(approval.id) } }
        let outcome: JSON = ["kind": "result", "value": .string(allow ? "allowed-once" : "rejected")]
        guard await respond(approval.id, outcome: outcome), generation == owner, !isRetired else { return }
        removeApproval(approval.id, session: session)
    }

    /// Settle a held question: `{kind:"result", value}`, `{kind:"rejected", error}` or `{kind:"next"}`.
    /// A user answer, a plan rejection and a timer can race for the same event.
    /// Keep it available for retry if delivery failed. A cancellation from the
    /// host while awaiting the RPC wins over the late acknowledgement.
    @discardableResult
    func settleQuestion(_ eventId: String, session: String, outcome: JSON) async -> Bool {
        func held() -> Bool {
            questionRequests[session]?.contains(where: { $0.eventId == eventId }) == true
        }
        guard !isRetired, held(), sendingReplies.insert(eventId).inserted else { return false }
        let owner = generation
        defer { if generation == owner { sendingReplies.remove(eventId) } }
        guard await respond(eventId, outcome: outcome, reportFailure: false),
              generation == owner, !isRetired, held() else { return false }
        removeQuestion(eventId, session: session)
        return true
    }

    @discardableResult
    private func respond(_ eventId: String, outcome: JSON, reportFailure: Bool = true) async -> Bool {
        guard let clientId = eventsClientId else { return false }
        do {
            try await client.call("$events/result", ["clientId": .string(clientId), "eventId": .string(eventId), "outcome": outcome])
            return true
        } catch {
            if reportFailure { showToast(error.localizedDescription, tone: .warning) }
            return false
        }
    }

    // MARK: Session and workspace actions

    /// A new conversation in `workspace`; a blank session already there is reused
    /// (the engine hands it back while it is still blank), so opening "new" twice adds nothing.
    /// `agentPreset` binds the new session to a preset; only a blank session already on it is reused.
    ///
    /// As the web does, the new session goes into `sessions` as soon as the engine names it, and a
    /// second ask for the same workspace and preset while the first is out waits for it instead of
    /// making another (`connecting` in the web's navigation). A busy engine answers late or not at
    /// all; past `createDeadline` it is an error to show, not a tap that did nothing.
    func createSession(in workspace: Workspace, agentPreset: String? = nil) async throws -> String {
        if let pending = creating[workspace.id], pending.agentPreset == agentPreset {
            return try await pending.task.value
        }
        let token = UUID()
        let task = Task { try await makeSession(in: workspace, agentPreset: agentPreset) }
        creating[workspace.id] = (token, agentPreset, task)
        defer { if creating[workspace.id]?.token == token { creating[workspace.id] = nil } }
        return try await task.value
    }

    /// New conversations on their way, by workspace.
    @ObservationIgnored private var creating: [String: (token: UUID, agentPreset: String?, task: Task<String, Error>)] = [:]

    private func makeSession(in workspace: Workspace, agentPreset: String?) async throws -> String {
        var request: [String: JSON] = ["workspaceId": .string(workspace.id)]
        // The web's choice of a blank one to hand the engine: in this workspace, at its folder, not
        // archived, and on the preset asked for when the list knows the one it is on.
        let reusable = workspace.sessionIds.first { id in
            guard let summary = sessions[id], summary.blank, !archived.contains(id),
                  (summary.cwd ?? workspace.path) == workspace.path else { return false }
            guard let agentPreset, let listed = presetId(of: id) else { return true }
            return listed == agentPreset
        }
        if let reusable { request["sessionId"] = .string(reusable) }
        if let agentPreset { request["agentPreset"] = .string(agentPreset) }
        let client = self.client, arguments: JSON = ["request": .object(request)]
        let value = try await withThrowingTaskGroup(of: JSON.self) { group in
            group.addTask {
                #if DEBUG
                // `-dshCreateDelay 8`: the engine answers eight seconds late, to see the wait.
                let delay = UserDefaults.standard.double(forKey: "dshCreateDelay")
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                #endif
                return try await client.call("session/create", arguments)
            }
            group.addTask {
                try await Task.sleep(for: Self.createDeadline)
                throw EngineError(code: "TIMEOUT", message: String(localized: "引擎正忙，没有及时回应"), detail: .null)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        let id = value["sessionId"].string ?? ""
        notePlaceholder(id, cwd: workspace.path)
        // The engine would not take the blank one named: the list thought it blank, and it is not
        // (it has been written to since). Its projections say what it is now (the web's `createNamed`).
        if let reusable, reusable != id {
            Task {
                guard await refreshProjections(of: reusable) else { return }
                let values = projectionCache[reusable] ?? .null
                if let title = values["title"].string, !title.isEmpty { record(.title(reusable, title)) }
                noteListMetadata(reusable, values["sessionListMetadata"])
            }
        }
        return id
    }

    /// How long a new conversation waits for the engine. Long enough for one that is still
    /// loading its plugins after a restart, which is when it is slowest to answer.
    private static var createDeadline: Duration {
        #if DEBUG
        // `-dshCreateDeadline 5`: give up after five seconds, to see the failure.
        let seconds = UserDefaults.standard.double(forKey: "dshCreateDeadline")
        if seconds > 0 { return .seconds(seconds) }
        #endif
        return .seconds(30)
    }

    /// A `{en, zh?…}` display string in the reader's language (plain strings pass through).
    func localized(_ value: JSON) -> String? {
        if let string = value.string { return string }
        let object = value.object
        guard !object.isEmpty else { return nil }
        if AppLanguage.isChinese, let zh = AppLanguage.chinese(in: object) { return zh }
        return object[AppLanguage.primary]?.string ?? object["en"]?.string ?? object[""]?.string ?? object.values.first?.string
    }

    /// Run a small action; a failure is a warning toast with the engine's message
    /// (`lastError`, the alert, is for failures that leave the app unusable).
    @discardableResult
    func perform(_ action: @escaping () async throws -> JSON) async -> Bool {
        do { _ = try await action(); return true } catch {
            showToast(error.localizedDescription, tone: .warning)
            return false
        }
    }
}

/// A value observed by itself, for state that is kept per key: the views that read one key are
/// redrawn when it changes, and no others. Compares before mutating so writing an equal value
/// never triggers `@Observable` notifications.
@Observable
final class Tracked<Value: Equatable> {
    private var storage: Value
    var value: Value {
        get { storage }
        set { if storage != newValue { storage = newValue } }
    }
    init(_ value: Value) { storage = value }
}
