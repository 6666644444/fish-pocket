import ActivityKit
import AVFoundation
import BackgroundTasks
import SwiftUI
import UIKit
import UserNotifications

/// Keeps the engine running while the app is off screen and something needs it. iOS suspends
/// the whole process shortly after the app leaves the screen, and with it Node: agent turns,
/// automations and dev servers all freeze until the app comes back.
///
/// - Always: a UIKit background task gives in-flight turns the usual ~30 s grace, ended early
///   once nothing is running.
/// - The 后台保活 →「静音音频」switch (on by default; in 设置, `KeepAliveSection`): silent, mixable audio keeps the process alive (the `audio` background
///   mode). With「仅在有未完成任务或计划时」on, only while Firefly has work
///   that needs this engine (a running session, a background job, a switched-on automation, a
///   connected chat app, or an enabled heartbeat delivery; `AppModel.keepsAppAlive`): once that list stays empty for `linger`, the
///   audio stops and the system suspends the app as it would any other; nothing wakes it until the
///   user is back. With it off, the audio plays the whole time the app is off screen.
/// - The 后台保活 →「任务续跑」switch (iOS 26+, off by default): a
///   `BGContinuedProcessingTask` when the app leaves the screen with sessions running, so a turn
///   can finish off screen; the system shows its progress and the user can stop it there. Not
///   submitted for work the user watches to the end.
@MainActor
final class BackgroundKeeper {
    static let shared = BackgroundKeeper()
    /// 静音音频: the setting the app has had from the start, so a switch turned off stays off.
    static let enabledKey = "backgroundKeepAlive"
    /// 仅在有未完成任务或计划时.
    static let onDemandKey = "backgroundKeepAliveOnDemand"
    static let onDemandDefault = false
    static let continuedKey = "continuedProcessing"
    /// Matches `BGTaskSchedulerPermittedIdentifiers` in project.yml.
    private static let taskPrefix = (Bundle.main.bundleIdentifier ?? "com.wsw.dsh-ios") + ".task"
    static let refreshIdentifier = (Bundle.main.bundleIdentifier ?? "com.wsw.dsh-ios") + ".refresh"
    /// How long the audio outlasts the work: a group's members answer one after another, a
    /// subagent hands back, an agent starts its next round, each after a short gap.
    private static let linger: Duration = .seconds(75)

    /// Keep running with silent audio.
    var enabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
    /// Only while there is work.
    var onDemand: Bool { UserDefaults.standard.object(forKey: Self.onDemandKey) as? Bool ?? Self.onDemandDefault }
    /// Continued-processing tasks.
    var continuedEnabled: Bool { UserDefaults.standard.bool(forKey: Self.continuedKey) }

    private var inBackground = false
    /// A voice call is on (`setCallActive`).
    private var callActive = false
    /// Between losing focus and going to the background: the last moment a continued task can be submitted.
    private var leaving = false
    /// Titles of the places with sessions at work (the continued task's subtitle).
    private var running: [String] = []
    private var runningSessions = Set<String>()
    private var turnOutcomes: [String: TurnOutcome] = [:]
    /// A replay after a lost stream cannot certify a turn tracked before the gap.
    private(set) var turnEvidenceGeneration: UInt64 = 0
    private var systemCompletions: [String: Int] = [:]
    private var banners = TurnBanner()
    private var backgroundEpoch: UInt64 = 0
    private var lease = ContinuedTurnLease()
    private var pendingOutcome: Task<Void, Never>?
    /// The 活动 tab lists work that needs the engine: sessions, jobs, automations, chat apps (`update`).
    private var listed = false
    /// What the keeper goes by: the 活动 tab's verdict, or in a debug build the probe's.
    private var busy: Bool {
        #if DEBUG
        if let probe = Self.probe {
            guard inBackground, let leftAt else { return false }
            let away = Date().timeIntervalSince(leftAt)
            return away >= probe.after && away < probe.after + probe.length
        }
        #endif
        return listed
    }
    /// The app is to be kept running now, the switches and a call aside.
    private var wanted: Bool { !onDemand || busy }
    #if DEBUG
    /// `-dshKeepAliveProbe "<after>,<for>"` (debug builds, for a phone, where the system really
    /// suspends the app): stands in for the 活动 tab with work that turns up `after` seconds after
    /// the app leaves the screen and lasts `for` seconds, to watch the keeper in
    /// keepalive-diagnostics.log without making real work. `0,0` is never any work.
    private static let probe: (after: Double, length: Double)? = {
        let parts = (UserDefaults.standard.string(forKey: "dshKeepAliveProbe") ?? "").split(separator: ",").compactMap { Double($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }()
    /// When the app last left the screen (the probe's clock).
    private var leftAt: Date?
    #endif
    /// Re-reads the session list; set by the current engine connection.
    private var refresh: (() async -> Void)?
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private var pollTask: Task<Void, Never>?
    /// The wait before the audio stops once the work has run out.
    private var lingerTask: Task<Void, Never>?
    /// The live `BGContinuedProcessingTask` (typed loosely: the deployment target is iOS 17).
    private var continued: AnyObject?
    private var submitted: (id: String, subtitle: String)?
    private var continuedSubtitle: String?
    /// The scheduler refused this round, or the user stopped it: no new request
    /// until the sessions go idle.
    private var halted = false
    private let audio = SilentAudio()

    private init() {
        #if DEBUG
        // Which process each later line comes from, when the log spans several launches.
        KeepAliveDiagnostics.note("launched pid=\(ProcessInfo.processInfo.processIdentifier) probe=\(Self.probe.map { "\(Int($0.after)),\(Int($0.length))" } ?? "none")")
        #endif
    }

    func attach(refresh: @escaping () async -> Void) {
        self.refresh = refresh
    }

    /// After every change to what the 活动 tab lists: the places with sessions at work, and
    /// whether anything at all needs the engine. A list refresh by itself is not progress.
    func update(running titles: [String], sessions: Set<String>, keepAlive: Bool) {
        running = titles
        runningSessions = sessions
        defer { flushBanners() }
        if keepAlive != listed { KeepAliveDiagnostics.note("work \(keepAlive ? "listed" : "none") background=\(inBackground)") }
        listed = keepAlive
        if titles.isEmpty {
            halted = false
            settleContinuedIfIdle()
        } else {
            pendingOutcome?.cancel()
            pendingOutcome = nil
            if leaving { startContinued() }
            updateContinuedProgress()
        }
        guard inBackground else { return }
        if !enabled {
            releaseIdleGrace()
        } else if wanted {
            lingerTask?.cancel()
            lingerTask = nil
            if !callActive { audio.start() }
        } else if audio.playing {
            settle()
        }
    }

    func updateTurnOutcome(session: String, outcome: TurnOutcome?, live: Bool) {
        turnOutcomes[session] = outcome
        if !TurnBanner.hasIsland {
            banners.observe(session, outcome, live: live, background: inBackground && !callActive)
        }
        defer { flushBanners() }
        if systemCompletions[session] != outcome?.turn { systemCompletions.removeValue(forKey: session) }
        if submitted != nil || continued != nil {
            lease.observe(session: session, outcome: outcome, isRunning: runningSessions.contains(session),
                          liveStart: live && outcome?.phase == .running)
        }
        updateContinuedProgress()
        if running.isEmpty { settleContinuedIfIdle() }
    }

    func invalidateTurnOutcomes() {
        turnOutcomes.removeAll()
        systemCompletions.removeAll()
        markContinuedOutcomeUncertain()
    }

    func markContinuedOutcomeUncertain() {
        // Losing a stream removes our proof of success, not the system's execution window.
        turnEvidenceGeneration &+= 1
        banners = TurnBanner()
        if submitted != nil || continued != nil { lease.markEvidenceInterrupted() }
    }

    func turnOutcome(session: String) -> TurnOutcome? { turnOutcomes[session] }

    func showedSystemCompletion(session: String, turn: Int) -> Bool { systemCompletions[session] == turn }

    /// A switch changed; while off screen it takes effect at once. Turning 任务续跑
    /// off ends a live or pending task; turning it on applies from the next time
    /// the app leaves the screen (requests can only be submitted in the foreground).
    func settingsChanged() {
        if !continuedEnabled { finishContinued(reason: .disabled) }
        guard inBackground else { return }
        if shouldPlay { audio.start() } else { stopKeeping() }
    }

    /// A voice call keeps the app running with its own audio session, which the silent audio's
    /// would replace: none while it lasts. Once it ends off screen, the silent audio is back only
    /// if it is still wanted (the 活动 tab still lists work, or 仅在有未完成任务或计划时 is off);
    /// otherwise the system may suspend the app as usual.
    func setCallActive(_ active: Bool) {
        callActive = active
        if active { MigrationManager.shared.interrupt() }
        KeepAliveDiagnostics.note("call \(active ? "on" : "off") busy=\(busy)")
        guard inBackground else { return }
        if active { stopKeeping() } else if shouldPlay { audio.start() }
    }

    /// Off screen, the silent audio plays only while all of these hold.
    private var shouldPlay: Bool { enabled && wanted && !callActive }

    func scenePhaseChanged(to phase: ScenePhase) {
        switch phase {
        case .active:
            if inBackground { KeepAliveDiagnostics.note("foreground") }
            leaving = false
            inBackground = false
            backgroundEpoch &+= 1
            banners.foreground()
            pollTask?.cancel()
            stopKeeping()
            endGrace()
        case .background:
            leaving = false
            guard !inBackground else { return }
            inBackground = true
            scheduleAppRefresh()
            #if DEBUG
            leftAt = Date()
            #endif
            beginGrace()
            KeepAliveDiagnostics.note("background busy=\(busy) enabled=\(enabled) onDemand=\(onDemand) call=\(callActive)")
            // Nothing to keep: the grace lets the engine finish what it is writing, then the
            // system suspends the app. Work that turns up within it still starts the audio.
            if shouldPlay { audio.start() }
            poll()
        default:
            // Still in the foreground: submit for what is running, and refresh for
            // work the cached list missed (an automation, a session not on screen).
            leaving = !inBackground
            if leaving { startContinued() }
            Task { await refresh?() }
        }
    }

    // MARK: App refresh

    private func scheduleAppRefresh() {
        guard UIApplication.shared.backgroundRefreshStatus == .available else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshIdentifier)
        request.earliestBeginDate = Date.now.addingTimeInterval(30 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("[background-refresh] could not schedule: \(error)")
        }
    }

    func refreshAppContent() async {
        scheduleAppRefresh()
        guard !Task.isCancelled, let refresh else { return }
        await refresh()
        guard !Task.isCancelled else { return }
        WidgetSnapshotWriter.shared.refresh(immediately: true)
    }

    // MARK: Keeping alive

    /// The work ran out while the audio plays: after `linger`, one more look, then let go.
    private func settle() {
        guard lingerTask == nil else { return }
        lingerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.linger)
            guard !Task.isCancelled else { return }
            await self?.refresh?()
            guard let self, !Task.isCancelled else { return }
            self.lingerTask = nil
            guard self.inBackground, !self.wanted else { return }
            KeepAliveDiagnostics.note("nothing left to run; letting the system suspend the app")
            self.stopKeeping()
            self.endGrace()
        }
    }

    private func stopKeeping() {
        lingerTask?.cancel()
        lingerTask = nil
        audio.stop()
    }

    // MARK: Grace period

    // Keep the existing grace through the stock island's idle handoff. Only the
    // agent activity is relevant, not a call or a card retained after it ended.
    nonisolated static func needsActivityGrace(_ states: [ActivityState]) -> Bool {
        states.contains { $0 == .active || $0 == .stale }
    }

    func releaseIdleGrace() {
        guard inBackground, !enabled, running.isEmpty, grace != .invalid,
              !LiveActivityController.shared.hasPendingEnd,
              !Self.needsActivityGrace(Activity<DshActivityAttributes>.activities.map(\.activityState)) else { return }
        // The existing background refresh rechecks this after the island ends.
        endGrace()
    }

    private func beginGrace() {
        guard grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "dsh-engine") { [weak self] in
            MainActor.assumeIsolated {
                KeepAliveDiagnostics.note("grace expired")
                self?.endGrace()
            }
        }
    }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    /// Off screen no view drives refreshes; ask the engine directly.
    private func poll() {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                await refresh?()
                // A gap between these lines is time the app spent suspended.
                KeepAliveDiagnostics.note("awake busy=\(busy) audio=\(audio.playing)")
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    // MARK: Continued processing (iOS 26)

    private var subtitle: String {
        running.count == 1 ? running[0] : String(localized: "\(running.count) 个会话进行中")
    }

    private func startContinued() {
        guard #available(iOS 26.0, *), continuedEnabled, !running.isEmpty, continued == nil, submitted == nil, !halted else { return }
        // Info.plist permits `<prefix>.*`; handlers are registered per concrete
        // identifier (registering the wildcard itself is not supported), and
        // continued-processing handlers may be registered after launch.
        let identifier = "\(Self.taskPrefix).\(UUID().uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated { self.run(task, submittedAs: identifier) }
        }
        guard registered else { return }
        let initialSubtitle = subtitle
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: String(localized: "DSH 任务进行中"), subtitle: initialSubtitle)
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            submitted = (identifier, initialSubtitle)
            lease = ContinuedTurnLease(running: runningSessions, outcomes: turnOutcomes)
        } catch {
            halted = true
            print("[keepalive] continued task not submitted: \(error)")
        }
    }

    @available(iOS 26.0, *)
    private func run(_ task: BGTask, submittedAs identifier: String) {
        guard let task = task as? BGContinuedProcessingTask else { return }
        // Cancellation is asynchronous; a late delivery cannot claim a newer request's slot.
        guard let request = submitted, request.id == identifier else {
            task.setTaskCompleted(success: false)
            return
        }
        submitted = nil
        defer { flushBanners() }
        guard continuedEnabled, !running.isEmpty else {
            task.setTaskCompleted(success: false)
            return
        }
        continued = task
        continuedSubtitle = request.subtitle
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.continued === task else { return }
                self.halted = true
                self.finishContinued(reason: .expired)
            }
        }
        updateContinuedProgress()
    }

    private func updateContinuedProgress() {
        guard submitted != nil || continued != nil else { return }
        for id in runningSessions { lease.observe(session: id, outcome: turnOutcomes[id], isRunning: true) }
        guard #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask else { return }
        let total = Int64(max(1, lease.count))
        let completed = Int64(lease.completed)
        if task.progress.totalUnitCount != total { task.progress.totalUnitCount = total }
        if task.progress.completedUnitCount != completed { task.progress.completedUnitCount = completed }
        guard !running.isEmpty else { return }
        let currentSubtitle = subtitle
        if continuedSubtitle != currentSubtitle {
            continuedSubtitle = currentSubtitle
            task.updateTitle(String(localized: "DSH 任务进行中"), subtitle: currentSubtitle)
        }
    }

    private func settleContinuedIfIdle() {
        guard submitted != nil || continued != nil else { return }
        if let success = lease.success {
            finishContinued(reason: success ? .completed : .unsuccessful)
            return
        }
        guard pendingOutcome == nil else { return }
        // Status and projection frames use separate streams. Give the durable end a chance
        // to arrive, but never convert missing evidence into success.
        pendingOutcome = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, self.running.isEmpty else { return }
            self.finishContinued(reason: .unknown)
        }
    }

    private enum ContinuedEnd: String {
        case completed, unsuccessful, unknown, disabled, expired
    }

    private func canNotify(_ id: String, turn: Int) -> Bool {
        guard inBackground, UIApplication.shared.applicationState == .background,
              !callActive, !CallCenter.shared.active, !TurnBanner.hasIsland,
              !showedSystemCompletion(session: id, turn: turn),
              let app = EngineConnection.shared.app, app.connected, !app.isRetired,
              let row = app.sessions[id], !row.running, !row.isSubagent, !row.blank,
              !app.botTeam.teamSessionIds.contains(id),
              !app.heartbeatBindings.hiddenEngineSessionIds.contains(id),
              !app.heartbeatBindings.hiddenFishSessionIds.contains(id),
              let outcome = turnOutcomes[id], outcome.turn == turn, outcome.phase == .completed,
              app.control(id, "inbox")?["next-turn"].array.isEmpty != false else { return false }
        return !app.sessions.values.contains { $0.running && $0.isSubagent && app.rootSession(of: $0.id) == id }
    }

    private func flushBanners() {
        guard !banners.pending.isEmpty, submitted == nil, continued == nil else { return }
        for (id, n) in banners.pending {
            // Keep the ticket until the last child status settles.
            if let app = EngineConnection.shared.app,
               app.sessions.values.contains(where: { $0.running && $0.isSubagent && app.rootSession(of: $0.id) == id }) { continue }
            let eligible = canNotify(id, turn: n)
            guard banners.take(id, active: runningSessions.contains(id), systemPending: false,
                               systemHandled: showedSystemCompletion(session: id, turn: n),
                               eligible: eligible, hasIsland: TurnBanner.hasIsland) != nil else { continue }
            let generation = turnEvidenceGeneration, epoch = backgroundEpoch
            Task { @MainActor in
                let center = UNUserNotificationCenter.current()
                let settings = await center.notificationSettings()
                guard settings.authorizationStatus == .authorized, settings.alertSetting == .enabled,
                      generation == turnEvidenceGeneration, epoch == backgroundEpoch,
                      canNotify(id, turn: n) else { return }
                let content = UNMutableNotificationContent()
                content.title = String(localized: "任务已完成")
                content.sound = .default
                let request = UNNotificationRequest(identifier: "fish-turn-" + UUID().uuidString, content: content, trigger: nil)
                try? await center.add(request)
            }
        }
    }

    private func finishContinued(reason: ContinuedEnd) {
        defer { flushBanners() }
        guard #available(iOS 26.0, *) else { return }
        pendingOutcome?.cancel()
        pendingOutcome = nil
        let completedTurns = lease.completedTurns
        lease = ContinuedTurnLease()
        if let request = submitted {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: request.id)
            submitted = nil
        }
        guard let task = continued as? BGContinuedProcessingTask else { return }
        continued = nil
        continuedSubtitle = nil
        task.expirationHandler = nil
        KeepAliveDiagnostics.note("continued ended: \(reason.rawValue)")
        if reason == .completed {
            systemCompletions.merge(completedTurns) { _, latest in latest }
            let done = String(localized: "已完成")
            task.updateTitle(done, subtitle: done)
        }
        task.setTaskCompleted(success: reason == .completed)
    }
}

/// Plays silence through a mixable `.playback` session: the app keeps running
/// in the background without taking over the user's audio or Now Playing.
@MainActor
private final class SilentAudio {
    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []

    var playing: Bool { engine != nil }

    func start() {
        guard engine == nil else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
            buffer.frameLength = buffer.frameCapacity
            memset(buffer.floatChannelData![0], 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            // Started off screen, the engine can stop again at once (the session interrupted or
            // reconfigured), and `play()` on a stopped engine raises, which no `catch` here sees.
            guard engine.isRunning else {
                KeepAliveDiagnostics.note("silent audio failed: the engine stopped as it started")
                return
            }
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            self.engine = engine
            KeepAliveDiagnostics.note("silent audio on")
        } catch {
            KeepAliveDiagnostics.note("silent audio failed: \(error)")
            return
        }
        // A call or another app's non-mixable audio stops the engine; resume after it.
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let ended = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.ended.rawValue
                if ended { MainActor.assumeIsolated { self?.restart() } }
            },
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restart() }
            },
        ]
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let engine else { return }
        engine.stop()
        self.engine = nil
        KeepAliveDiagnostics.note("silent audio off")
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func restart() {
        guard engine != nil else { return }
        stop()
        start()
    }
}

/// What keeps the app alive off screen, step by step: `[keepalive]` lines on the console and,
/// in a debug build, `keepalive-diagnostics.log` in the app's documents, to read from a phone
/// (`devicectl device copy from --domain-type appDataContainer`) after leaving the app for a
/// while. Off screen an `awake` line comes every 10 s; a longer gap is time spent suspended.
enum KeepAliveDiagnostics {
    #if DEBUG
    private static let queue = DispatchQueue(label: "keepalive.diagnostics")
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withTime, .withFractionalSeconds, .withColonSeparatorInTime]
        return formatter
    }()
    private static let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
        .appendingPathComponent("keepalive-diagnostics.log")
    #endif

    static func note(_ line: @autoclosure () -> String) {
        let line = line()
        print("[keepalive] \(line)")
        #if DEBUG
        let text = "\(formatter.string(from: Date())) \(line)\n"
        queue.async {
            guard let file else { return }
            if let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                if (try? handle.seekToEnd()) ?? 0 > 200_000 {
                    // Keep the newer half.
                    let data = (try? Data(contentsOf: file)) ?? Data()
                    try? (data.suffix(100_000) + Data(text.utf8)).write(to: file)
                    return
                }
                handle.write(Data(text.utf8))
            } else {
                try? Data(text.utf8).write(to: file)
            }
        }
        #endif
    }
}
