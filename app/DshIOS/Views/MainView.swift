import StoreKit
import SwiftUI

/// The root. From iOS 18 the system's adaptable tab bar in every width: 会话, Bot, 应用, 探索 and 设置,
/// at the bottom on a phone, at the top or as a sidebar where there is room (iPad, iPhone Duo open).
/// The 会话 tab pushes a conversation over its list where it is narrow and keeps one beside it where it
/// is wide. On an iPhone before iOS 18 the same tabs, on the tab bar of that time (always at the
/// bottom). On an iPad before iOS 18 the session list is the split view's sidebar beside a
/// conversation, always (with nothing selected a blank session opens), and where the window is
/// narrow a drawer that slides in from the left.
struct MainView: View {
    /// The phone's tabs.
    enum HomeTab: Hashable { case sessions, bot, todo, explore }

    enum Sheet: String, Identifiable { case settings, modelSettings, plugins, store, schedules, signIn, cordis, share, watch, capabilities, connectors, phoneControl, remote, fishPocket, deepSeekAccount, miniApps, imageGen, shortcuts, callDial, dataExport, todo, mistakeReview; var id: String { rawValue } }

    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.requestReview) private var requestReview
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @AppStorage("dsh.currentWorkspace") private var workspaceId = ""
    @State private var selection: String?
    @State private var sheet: Sheet?
    #if DEBUG && targetEnvironment(simulator)
    @State private var officePreviewSession: String?
    #endif
    /// In regular width the plugin store takes the conversation's place beside the sidebar.
    @State private var storeOpen = false
    @State private var webOpen = false
    /// The Bot pages take the conversation's place (the drawer's Bot card opens them).
    @State private var botOpen = false
    @State private var botPath: [BotRoute] = []
    /// The sidebar, in regular width.
    @State private var sidebar = NavigationSplitViewVisibility.all
    @State private var windowWidth: CGFloat = 0
    /// When the window last changed width: a list shown just after is the system's (`listMoved`).
    @State private var windowResized = Date.distantPast
    /// Where this window's page in front has its composer, for the notices above it.
    @State private var docks = BottomDocks()
    /// The window's width as the app left the screen: the split view keeps it while out of sight (`split`).
    @State private var widthOnLeaving: CGFloat?
    @State private var searchRequest = 0
    @State private var drawerOpen = false
    @State private var tab = HomeTab.sessions
    /// The 会话 tab's stack: the conversation on screen (`selection`) on top of the list.
    @State private var sessionsPath: [DrawerView.Route]
    /// Single-column phone chats pushed over the whole `TabView` (`CompactChatHost`) so the
    /// bottom tab bar slides 1:1 with the list on push and interactive swipe-back with zero delay.
    @State private var compactChatPath: [CompactChatRoute]
    /// What the page pushed there shows. Left as it is when the page goes, as it slides off.
    @State private var pushedSession: String?
    /// The 探索 tab's stack: the plugin store is pushed on it when something asks for it.
    @State private var explorePath: [ExploreTabView.Route] = []
    /// The 会话 tab's own split view, where it is wide: the list can make way for the workbench.
    @State private var sessionsColumns = NavigationSplitViewVisibility.all
    /// The Bot tab's, as the 会话 tab's: the Bot list beside the chat.
    @State private var botColumns = NavigationSplitViewVisibility.all
    /// Each list as the workbench beside the conversation borrows its room (`LentList`): the sidebar
    /// of an iPad before iOS 18, the 会话 tab's list, the Bot tab's.
    @State private var sidebarList = LentList()
    @State private var sessionsList = LentList()
    @State private var botList = LentList()
    /// What each of those split views has for the workbench (`WorkbenchRoom`).
    @State private var rooms = SplitRooms()
    /// `rooms` as the app left the screen, kept while it is drawn at other widths out of sight:
    /// followed, the list went and came back there, and the workbench turned into a sheet.
    @State private var roomsOnLeaving: SplitRooms?
    @State private var drag: CGFloat = 0
    /// The way a drag on the shell set off, fixed by its first move; nil between drags.
    /// A plain reference filled by the drawer's rows.
    @State private var rowFrames = DrawerRowFrames()
    /// The tab bar's badges, as `HomeBadgeCounter` counts them.
    @State private var badges = HomeBadges()
    /// Moves on whenever the person goes somewhere (another conversation, back to the list, another
    /// tab, the Bot pages) or asks for another new conversation (`beginNavigation`): a new
    /// conversation still being made then leaves them where they went, or gives way to the newer one.
    @State private var navigationMark = 0
    @State private var onboarding: Onboarding?
    /// 「添加 API Key」 was chosen in the sign-in sheet: its key editor follows once that sheet is gone.
    @State private var keyEditorRef: String?
    /// 「Fish Pocket 账号」 was chosen in the sign-in sheet: its page follows once that sheet is gone.
    @State private var fishPocketAfterOnboarding = false
    /// The ask for a rating or a share (`SupportPrompt`'s `.support`).
    @State private var supportDialog = false
    /// 「新功能」 after an update (`WhatsNew`).
    @State private var whatsNew: WhatsNew.Release?
    /// What the launch screen's repair did to get the engine up (NodeEngine.takeRecoveryReport).
    @State private var recovered: [RecoveryState.Action]?
    /// It was shown: no update toast on top of it this time.
    @State private var newsShown = false
    /// 「在电脑上新建会话」, once whatever sheet asked for it has gone.
    @State private var remoteTarget: RemoteSessionTarget?
    /// The launch has gone back to the page the app was last on (`place`); from then on the page
    /// in front is kept for the next launch. A window opened on a session stays on it.
    @State private var placeRestored: Bool
    /// The launch's blank conversation (`launched`) is not made yet: the engine restarting as it was
    /// asked for (the first launch of an update installs its plugins and restarts twice) cut the
    /// request, and it is asked for again once the engine is back.
    @State private var launchConversationOwed = false
    /// The launch went back to a Bot page: the blank conversation made under it does not take its place.
    @State private var launchedUnderBot = false

    /// A `fishpocket://` link this window received (`RootView`), until it is followed.
    @Binding private var link: LinkRequest?

    /// `session`: the one this window opened on, when it opened on one.
    init(session: String? = nil, link: Binding<LinkRequest?> = .constant(nil)) {
        _selection = State(initialValue: session)
        _sessionsPath = State(initialValue: session == nil ? [] : [.conversation])
        _pushedSession = State(initialValue: session)
        _compactChatPath = State(initialValue: session.map { [.session($0)] } ?? [])
        _placeRestored = State(initialValue: session != nil)
        _link = link
    }

    /// The page in front, as it is kept for the next launch: a conversation, the Bot list, a
    /// Bot's chat or a group.
    private var place: String? {
        // On the tab bar only 会话 and Bot are kept: from the other tabs the next launch goes back
        // to whichever of the two was last in front.
        if usesTabs, tab != .sessions, tab != .bot { return nil }
        // On the tab bar the list with nothing pushed is a place too: the next launch stays there.
        guard botOpen else { return selection.map { "session:\($0)" } ?? (usesTabs ? "sessions" : nil) }
        switch botPath.last {
        case .bot(let id)?: return "bot:\(id)"
        case .room(let id)?: return "room:\(id)"
        case nil: return "bots"
        }
    }

    /// Back to the page the app was last on, when it is still there; a link or a notification
    /// that opened the app has already picked its own.
    private func restorePlace() {
        #if DEBUG && targetEnvironment(simulator)
        // last-place.txt takes priority over the legacy -dsh.lastPlace argument.
        // Do not mount a previous simulator session under the isolated fixture.
        if TimelineFixture.visualRun != nil { return }
        #endif
        guard selection == nil, let kept = PlaceStore.shared.read() else { return }
        let parts = kept.split(separator: ":", maxSplits: 1).map(String.init)
        let id = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "session":
            // A session on a computer is taken on trust while signed in: its page says so if it has gone.
            // A Bot's own session is its chat's, not a conversation to put back.
            if RemoteStore.sessionId(of: id) != nil ? app.remote.signedIn : app.workspace(of: id).map({ !isTeamWorkspace($0) }) == true && !app.isArchived(id) { selection = id }
        case "bot": openBots([.bot(id)])
        case "room": openBots([.room(id)])
        case "bots": openBots([])
        default: break
        }
    }

    private func openBots(_ path: [BotRoute]) {
        launchedUnderBot = true
        botOpen = true
        if usesTabs { tab = .bot }
        botPath = path
        if usesCompactChatHost { compactChatPath = path.map(CompactChatRoute.bot) }
    }

    /// The credential sheets (`settings.onboarding`'s steps). Unlike the web they never open by
    /// themselves at launch: the interface comes first, and a message sent with nothing to answer
    /// it asks for them (`SessionModel`), as do the sign-in buttons.
    enum Onboarding: Identifiable {
        case signIn(ref: String, autoStart: Bool = false)
        case key(ref: String)
        var id: String {
            switch self {
            case .signIn: "sign-in"
            case .key: "key"
            }
        }
    }

    /// Where a new conversation goes: the current workspace, else the first-use one, never the Bot
    /// team's, which holds the Bots' sessions alone (a blank one there would be reused: a Bot's chat).
    private var workspace: Workspace? {
        let usable = app.workspaces.filter { !isTeamWorkspace($0) }
        return usable.first { $0.id == workspaceId } ?? usable.first { $0.title == "default-workspace" } ?? usable.first ?? app.workspaces.first
    }

    /// The Bot team's workspace: by the team's word once it answers, before that (the launch races the
    /// Bot plugin) by ds-bot's default folder. The engine lists it before the first-use workspace.
    private func isTeamWorkspace(_ workspace: Workspace) -> Bool {
        workspace.id == app.botTeam.teamWorkspaceId
            || workspace.path.hasSuffix("/.dsh/bot/workspace")
            || workspace.path.hasSuffix("/.dsh-fish/home")
            || app.heartbeatBindings.hiddenFishWorkspaceIds.contains(workspace.id)
    }

    /// The workspace a session shown here belongs to becomes the current one; the Bot team's never does.
    private func remember(workspaceOf id: String) {
        if let owner = app.workspace(of: id), !isTeamWorkspace(owner), workspaceId != owner.id { workspaceId = owner.id }
    }

    /// A button of the support dialog: the ask is answered for good.
    private func settleSupport(then action: () -> Void) {
        Haptics.tap()
        SupportPrompt.settle()
        supportDialog = false
        action()
    }

    /// The width the layout is made for: the size class, as it was last seen on screen. Leaving the
    /// screen, iOS draws the app at its other width for the app switcher's snapshot and then back
    /// (iPhone Duo open: folded, then open again). Following that would make the layout over twice
    /// out of sight, and whatever a page had presented (a file's preview) would be gone, or on a
    /// device be left standing empty.
    @State private var settledWidth: UserInterfaceSizeClass?
    /// iPhone Duo: the workbenches open as a fold makes the tab view again, open again after it.
    @State private var openWorkbenches = OpenWorkbenches()
    @State private var windowCommandsBox = WindowCommands.Box()
    @State private var openSessionBox = OpenSessionAction.Box()
    private var layoutWidth: UserInterfaceSizeClass? { settledWidth ?? sizeClass }

    /// Announcements are made once, so never under a sheet.
    private var canAnnounce: Bool {
        scenePhase == .active && onboarding == nil && sheet == nil && whatsNew == nil
    }

    /// The width's own root view, kept separate from `layout`'s modifier chains for fast type-checking.
    private var rootContent: some View {
        Group {
            if #available(iOS 18.0, *) {
                if sessionsSideBySide { tabLayout } else { compactTabHost(compactTabLayout) }
            } else if usesTabs {
                if sessionsSideBySide { phoneTabLayout } else { compactTabHost(compactPhoneTabLayout) }
            } else if layoutWidth == .regular {
                split
            } else {
                drawerLayout
            }
        }
        // Counted outside this body. Counted here, every change to the session list or to what the
        // Bots are doing would redraw this view, and with it the list and the conversation it builds.
        .background { HomeBadgeCounter(badges: $badges) }
    }

    /// The root layout with model-driven navigation and sheet requests attached.
    private var requestSyncedLayout: some View {
        rootContent
        // The drawer and the Bot pages, which have no way to the store themselves.
        .onChange(of: app.pluginStoreRequest) { _, token in
            guard token != nil, scenePhase != .background else { return }
            app.pluginStoreRequest = nil
            openPlugins()
        }
        .onChange(of: app.webRequest) { _, token in
            guard token != nil, scenePhase != .background else { return }
            app.webRequest = nil
            webOpen = true
        }
        .onChange(of: app.botTeam.openRequest?.token) { _, token in
            guard token != nil, let request = app.botTeam.openRequest else { return }
            app.botTeam.openRequest = nil
            sheet = nil
            storeOpen = false
            botOpen = true
            if usesTabs { tab = .bot }
            let pages = request.route.map { route in request.push && botPath.last != route ? botPath + [route] : [route] } ?? []
            // Before iOS 18 the stack in the split view's detail does not follow a path changed in
            // here, while the views are being updated: the page on screen stays as it is (a chat
            // shared to with the Bot list open never showed, and the next row tapped was pushed
            // over it). Changed a moment later, it does.
            if #available(iOS 18.0, *) {
                botPath = pages
                if usesCompactChatHost { compactChatPath = pages.map(CompactChatRoute.bot) }
            } else {
                Task {
                    botPath = pages
                    if usesCompactChatHost { compactChatPath = pages.map(CompactChatRoute.bot) }
                }
            }
            setDrawer(false)
        }
        .onChange(of: app.remoteRequest) { _, token in
            guard token != nil, scenePhase != .background else { return }
            app.remoteRequest = nil
            setDrawer(false)
            sheet = .remote
        }
        // Asked for from the sidebar, a conversation or a page inside a sheet: that sheet goes first.
        .onChange(of: app.remoteSessionRequest) { _, request in
            guard let request, scenePhase != .background else { return }
            app.remoteSessionRequest = nil
            setDrawer(false)
            let wait = sheet != nil
            sheet = nil
            Task {
                if wait { try? await Task.sleep(for: .milliseconds(450)) }
                remoteTarget = request
            }
        }
        .sheet(item: $remoteTarget) { RemoteNewSessionSheet(target: $0).sheetNotices() }
        // Signed out of remote control (or the server ended it): its conversation has nothing to show.
        .onChange(of: app.remote.signedIn) { _, signedIn in
            if !signedIn, RemoteStore.sessionId(of: selection) != nil { selection = nil }
        }
        // Its computer was taken off the account: the same.
        .onChange(of: app.remote.departed) { _, gone in
            if let id = RemoteStore.sessionId(of: selection), gone.contains(id) { selection = nil }
        }
        .onChange(of: app.modelSettingsRequest) { _, token in
            guard token != nil, scenePhase != .background else { return }
            app.modelSettingsRequest = nil
            sheet = .modelSettings
        }
        .onChange(of: app.connectorsRequest) { _, token in
            guard token != nil, scenePhase != .background else { return }
            app.connectorsRequest = nil
            sheet = .connectors
        }
        .onChange(of: app.phoneControlRequest) { _, token in
            guard token != nil, scenePhase != .background else { return }
            app.phoneControlRequest = nil
            sheet = .phoneControl
        }
        .fullScreenCover(isPresented: $webOpen) { WebFallbackView() }
    }

    /// The width's own layout, with tab/path synchronization and incoming link handling.
    private var layout: some View {
        requestSyncedLayout
        // The Live Activity and the widgets; a cold launch keeps the link until this view is up.
        .onChange(of: link?.token, initial: true) {
            guard let request = link else { return }
            link = nil
            Task { await follow(request.link) }
        }
        .onChange(of: workspaceId) { WidgetSnapshotWriter.shared.refresh() }
        .onAppear { settledWidth = sizeClass }
        .onChange(of: sizeClass) { _, size in
            if scenePhase == .active { settle(size) }
        }
        // On the tab bar the Bot pages are its Bot tab. A conversation left pushed under another
        // tab is not on screen: what finishes there meanwhile is marked unread, and the watch told.
        .onChange(of: tab) { _, tab in
            guard usesTabs else { return }
            navigationMark += 1
            botOpen = tab == .bot
            app.currentSession = shownSession
        }
        .onChange(of: botOpen) { _, open in
            if open { navigationMark += 1 }
            if usesTabs, open { tab = .bot }
        }
        // Back to the list on the 会话 tab: no conversation on screen any more.
        .onChange(of: sessionsPath) { _, path in
            guard usesTabs, !usesCompactChatHost, path.isEmpty, selection != nil else { return }
            navigationMark += 1
            selection = nil
        }
        // Back to the list or previous Bot chat in the phone's outer navigation controller.
        .onChange(of: compactChatPath) { _, path in
            guard usesCompactChatHost else { return }
            let topSession = path.last?.session
            if topSession != selection { selection = topSession }
            if path.last?.session == nil {
                let bots = path.compactMap(\.bot)
                if bots != botPath { botPath = bots }
            }
        }
        // Rotating a big iPhone or folding/unfolding iPhone Duo keeps the open chat in place.
        .onChange(of: sessionsSideBySide) { _, wide in
            guard usesTabs else { return }
            if wide {
                if let id = compactChatPath.last?.session {
                    pushedSession = id
                    sessionsPath = [.conversation]
                }
                compactChatPath = []
            } else if botOpen, !botPath.isEmpty {
                compactChatPath = botPath.map(CompactChatRoute.bot)
            } else if let selection {
                compactChatPath = [.session(selection)]
            } else {
                compactChatPath = []
            }
        }
    }

    /// The layout with what the window follows: its launch, the page it is on, and the requests
    /// the model raises. Apart from `body`, as `layout` is: one chain of all of it is more than
    /// the compiler type-checks in the time it allows itself (Xcode 26 gives up on it).
    private var shell: some View {
        layout
        .inkTint()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
            windowWidth = $0
            windowResized = .now
        }
        .focusedSceneValue(\.windowCommands, windowCommands)
        .task(id: app.workspaces.map(\.id)) { launched() }
        .onChange(of: place) { _, place in
            if placeRestored, let place { PlaceStore.shared.write(place) }
        }
        // Which store this copy came from: only an App Store install is asked for a rating.
        .task { await AppDistribution.refresh() }
        // The sidebar's 活动 row; on the tab bar the page is a tab.
        .onChange(of: app.todoRequest) { _, token in
            guard token != nil, scenePhase != .background else { return }
            app.todoRequest = nil
            if usesTabs { sheet = nil; tab = .todo } else { sheet = .todo }
        }
        // The sidebar's Mini Apps row; with the tab bar the page is a row of 探索.
        .onChange(of: app.miniAppsRequest) { _, token in
            guard token != nil, scenePhase != .background else { return }
            app.miniAppsRequest = nil
            openMiniApps()
        }
        // The sidebar's 快捷指令 row (an iPad before iOS 18); elsewhere the page is under 探索.
        .onChange(of: app.shortcutsRequest) { _, token in
            guard token != nil, scenePhase != .background else { return }
            app.shortcutsRequest = nil
            sheet = .shortcuts
        }
        .task(id: canAnnounce) {
            guard canAnnounce else { return }
            if let actions = NodeEngine.shared.takeRecoveryReport() {
                recovered = actions
                return
            }
            #if DEBUG && targetEnvironment(simulator)
            // A theme launch override looks like a legacy install to WhatsNew.noteLaunch().
            // Avoid unrelated release notes and update polling in this offline UI fixture.
            // Keep the recovery report above, and never mark anything seen here.
            if TimelineFixture.visualRun != nil { return }
            #endif
            if let release = WhatsNew.take() {
                newsShown = true
                whatsNew = release
                return
            }
            await UpdateChecker.shared.checkIfDue()
            guard !newsShown, let update = UpdateChecker.shared.takeAnnouncement() else { return }
            app.showToast(String(localized: "发现新版本 \(update.version)"), action: String(localized: "更新")) { openURL(update.url) }
        }
        // After a pause, and only into a quiet app: otherwise the next finished turn asks instead.
        .task(id: app.supportMoment) {
            guard app.supportMoment > 0 else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, canAnnounce, app.toast == nil, app.currentSession == selection,
                  !app.sessions.values.contains(where: \.running), let ask = SupportPrompt.take() else { return }
            switch ask {
            // The system decides whether its sheet shows, and never says.
            case .review: requestReview()
            case .support: supportDialog = true
            }
        }
        // Windows take turns: what is read is the one in front.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { app.cardClock.stopWatching() }
            if phase == .active {
                // Folded or opened while away: that one counts.
                settle(sizeClass)
                app.currentSession = shownSession
                ReadAloud.shared.scope = onScreen
                // The 错题复习 widget: what the model graded in a chat since (D53).
                Task { await LearningReviewSync.refresh(LearningClient(engine: app.client)) }
            }
            if phase == .background {
                widthOnLeaving = windowWidth
                roomsOnLeaving = rooms
            }
            if phase == .active { roomsOnLeaving = nil }
        }
        // Reading aloud belongs to the conversation on screen: moving to another one stops it.
        .onChange(of: onScreen, initial: true) { _, session in ReadAloud.shared.scope = session }
        // A cold launch: the 错题复习 widget's copy, once the plugins have had a moment (D53).
        .task {
            try? await Task.sleep(for: .seconds(3))
            await LearningReviewSync.refresh(LearningClient(engine: app.client))
        }
        .onChange(of: shownBotChat, initial: true) { _, chat in
            if app.botTeam.visibleChat != chat { app.cardClock.stopWatching() }
            app.botTeam.visibleChat = chat
        }
        .onChange(of: selection) { _, id in
            navigationMark += 1
            app.currentSession = shownSession
            if id != nil { launchConversationOwed = false }
            if usesTabs {
                showInTabs(id)
                return
            }
            if launchedUnderBot { launchedUnderBot = false } else { botOpen = false }
            if let id {
                remember(workspaceOf: id)
            } else {
                newConversation(in: workspace)
            }
        }
        // An archived current session leaves the main view (here, the drawer, a follow push).
        .onChange(of: app.archived) { _, archived in
            if let selection, archived.contains(selection) { self.selection = nil }
        }
        // A blank conversation lost to an engine restart: its successor takes its place, the page
        // staying where it is (no sheet closed, no tab changed).
        .onReceive(NotificationCenter.default.publisher(for: .blankConversationReplaced)) { note in
            guard let lost = note.userInfo?["lost"] as? String, let made = note.userInfo?["made"] as? String else { return }
            if selection == lost { selection = made }
            if pushedSession == lost { pushedSession = made }
        }
        // `app.open(session:)`: toasts, the subagent catalog, schedules…
        .onChange(of: app.openRequest?.token) { _, token in
            guard token != nil, scenePhase != .background, let id = app.openRequest?.id else { return }
            app.openRequest = nil
            // Asked for over a sheet (a toast there): the sheet goes, or the session opens unseen behind it.
            sheet = nil
            botOpen = false
            selection = id
            if usesTabs { showInTabs(id) }
            setDrawer(false)
        }
        .onChange(of: app.newSessionRequest?.token) { _, token in
            guard token != nil, scenePhase != .background, let request = app.newSessionRequest else { return }
            app.newSessionRequest = nil
            sheet = nil
            storeOpen = false
            // The conversation shows in place of the Bot pages too. The engine may hand back the
            // blank conversation already selected, and then no change of selection closes them.
            botOpen = false
            launchedUnderBot = false
            setDrawer(false)
            let mark = beginNavigation()
            Task {
                // The button turns into a spinner from the tap, the wait for the engine included.
                app.sessionStarts += 1
                defer { app.sessionStarts -= 1 }
                // As a link does: a request made as the app comes up (one typed in the Mini Apps bar)
                // waits for the workspaces, not dropped.
                guard await engineReady() else { return }
                let target = request.workspaceId.flatMap { id in app.workspaces.first { $0.id == id } } ?? workspace
                guard let target else { return }
                if workspaceId != target.id { workspaceId = target.id }
                await startConversation(in: target, mark: mark, agentPreset: request.agentPreset, draft: request.draft, prompt: request.prompt)
            }
        }
        .onChange(of: app.credentialRequest?.token) { _, token in
            guard token != nil, scenePhase != .background, let step = app.credentialRequest?.step else { return }
            app.credentialRequest = nil
            Task { await openCredentials(step) }
        }
        #if DEBUG
        .task { openForChecks() }
        #endif
    }

    /// The workspaces are known, and with them which sessions there are: back to the page the
    /// app was last on, or a blank conversation.
    private func launched() {
        guard !app.workspaces.isEmpty else { return }
        if !placeRestored {
            placeRestored = true
            restorePlace()
            // On the tab bar someone with no conversation yet has nothing to see in the list: the
            // new conversation page is where they start. Back from it is the (empty) list.
            launchConversationOwed = usesTabs && selection == nil && tab == .sessions && !hasConversations
            LaunchTrace.log("launch place: \(selection.map { "session \($0)" } ?? (botOpen ? "bots" : "sessions list")), new conversation owed: \(launchConversationOwed)")
        }
        // Asked for again with each engine that comes up (a new `AppModel`, so new workspaces here)
        // until it is made, while the list is still where they are; quietly: the failure is the
        // restart's, not theirs. Not while one is being made: it is shown when it is, and this one
        // would only follow it.
        if launchConversationOwed, !app.startingSession {
            if selection == nil, tab == .sessions, !hasConversations { newConversation(in: workspace, quietly: true) }
            else { launchConversationOwed = false }
        }
        if selection == nil, !usesTabs, !app.startingSession { newConversation(in: workspace, quietly: true) }
    }

    /// Any conversation of the user's, archived ones and those on a computer included; the Bots' are not.
    private var hasConversations: Bool {
        if app.remote.signedIn { return true }
        return app.workspaces.contains { !app.sessions(in: $0, includeArchived: true).isEmpty }
            || !app.sessions(in: nil, includeArchived: true).isEmpty
    }

    /// The conversation the user is looking at (`AppModel.currentSession`): on the tab bar, only
    /// while the 会话 tab is in front.
    private var shownSession: String? {
        usesTabs && tab != .sessions ? nil : selection
    }

    /// The tab bar is the layout (`layout`): in every width from iOS 18, and on an iPhone before
    /// it. An iPad before iOS 18 keeps the sidebar: the tab bar of that time stays at the bottom
    /// however wide the window is.
    private var usesTabs: Bool {
        if #available(iOS 18.0, *) { true } else { UIDevice.current.userInterfaceIdiom == .phone }
    }

    /// Where there is room for the session list beside the conversation, on the tab bar's 会话 tab,
    /// and for the Bot list beside the chat on its Bot tab.
    private var sessionsSideBySide: Bool { usesTabs && layoutWidth == .regular }

    /// Single-column phone with a bottom tab bar: chats push over the whole `TabView` inside an
    /// outer `UINavigationController` (`CompactChatHost`) for zero-delay 1:1 swipe-back transitions.
    private var usesCompactChatHost: Bool { usesTabs && !sessionsSideBySide }

    /// The window's width changed on screen (an iPad window resized, iPhone Duo folded or opened).
    private func settle(_ size: UserInterfaceSizeClass?) {
        guard size != layoutWidth else { return }
        // iPhone Duo: this makes the tab view again (`tabLayout`); what has its workbench open opens it again.
        if ThisDevice.isDuo { openWorkbenches.carry() }
        settledWidth = size
        // On an iPad before iOS 18, a window narrowed past the sidebar has no place beside it for the store.
        // The tab bar keeps its tabs in every width.
        if !usesTabs, size != .regular, storeOpen {
            storeOpen = false
            sheet = .store
        }
        // Wide again: the system put the 会话 tab's list away on the way down, before the
        // conversation was pushed over it. It comes back.
        if usesTabs, size == .regular {
            sessionsColumns = .all
            botColumns = .all
            // Made again, the list in its place: a workbench opened again (`OpenWorkbenches`)
            // asks for its room anew.
            sessionsList.lent = false
            botList.lent = false
        }
    }

    /// `selection` on the tab bar: a session is pushed on the 会话 tab, in front; none, it is popped.
    private func showInTabs(_ id: String?) {
        guard let id else {
            sessionsPath.removeAll()
            if usesCompactChatHost, compactChatPath.last?.session != nil {
                compactChatPath.removeAll()
            }
            return
        }
        remember(workspaceOf: id)
        launchedUnderBot = false
        tab = .sessions
        if usesCompactChatHost {
            if !botPath.isEmpty { botPath.removeAll() }
            guard compactChatPath.last != .session(id) else { return }
            guard !compactChatPath.isEmpty else {
                compactChatPath = [.session(id)]
                return
            }
            compactChatPath.append(.session(id))
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                if compactChatPath.last == .session(id), compactChatPath.count > 1 { compactChatPath = [.session(id)] }
            }
            return
        }
        // Over a conversation (新会话 in its bar), the page stays and shows the other one. The stack
        // is not touched: a page of each conversation, swapped for another in place, left the old
        // one on screen on a device until something else redrew; pushed over it and the old one
        // dropped after, it played a pop (the new page slid off and came back), and unanimated
        // it rebuilt the page, blank for a moment.
        pushedSession = id
        if sessionsPath.isEmpty { sessionsPath = [.conversation] }
    }

    #if DEBUG
    /// Screenshots and UI checks: `simctl launch … -dshOpen drawer|workbench|approval|question|timeline|settings|modelsettings|imagegen|plugins|store|schedules|signin|support|share|watch|connectors|whatsnew|capabilities|phonecontrol|shortcuts|remote|remotenew|start|fishpocket|credits|topup|miniapps|miniapp|export|todo|deskpet|deskpetworkshop`.
    /// `miniapp` opens the tool `-dshApp <id>` names.
    /// The conversation takes `workbench|filesearch|approval|question|timeline` itself; `filesearch` is the workbench's
    /// file search, with `-dshQuery <text>` to start it on a search.
    private func openForChecks() {
        switch UserDefaults.standard.string(forKey: "dshOpen") {
        case "drawer": drawerOpen = true
        case "settings": sheet = .settings
        case "modelsettings": sheet = .modelSettings
        case "plugins": sheet = .plugins
        case "store": openPlugins()
        case "schedules": sheet = .schedules
        case "signin": sheet = .signIn
        case "support": supportDialog = true
        case "share": sheet = .share
        case "watch": sheet = .watch
        case "connectors": sheet = .connectors
        case "imagegen": sheet = .imageGen
        case "whatsnew": whatsNew = WhatsNew.current
        case "capabilities": sheet = .capabilities
        case "phonecontrol": sheet = .phoneControl
        case "shortcuts": if usesTabs { tab = .explore; explorePath = [.shortcuts] } else { sheet = .shortcuts }
        // 探索 → 桌宠, and its 从工坊添加 page (`deskpetworkshop`), on the tabs only.
        case "deskpet", "deskpetworkshop": if usesTabs { tab = .explore; explorePath = [.deskPet] }
        case "remote": sheet = .remote
        // 「在电脑上新建会话」; without a remote sign-in its pickers are empty. Only once the conversation
        // the app reopens has been pushed: a sheet asked for during that does not come up (iOS 17, and
        // a slow launch on later systems).
        case "remotenew":
            Task {
                try? await Task.sleep(for: .seconds(5))
                remoteTarget = RemoteSessionTarget()
            }
        case "start": Task { await openCredentials(.start) }
        // `credits` goes on to 积分明细 (FishPocketPage pushes it when it sees the argument).
        case "fishpocket", "credits": sheet = .fishPocket
        // 设置 → 导出 Bot; `-dshExportGo YES` exports every Bot at once.
        case "export": sheet = .dataExport
        case "topup": app.fishPocket.quotaPrompt = true
        case "miniapps": openMiniApps()
        case "todo", "approval", "question":
            let target = UserDefaults.standard.string(forKey: "dshOpen")
            Task {
                guard await engineReady() else { return }
                // Debug launches must follow restoration, which can reset the selected tab.
                launched()
                if target == "todo" {
                    _ = beginNavigation()
                    if usesTabs { tab = .todo } else { sheet = .todo }
                } else if selection == nil {
                    newConversation(in: workspace)
                }
            }
        case "miniapp": MiniAppPresenter.open(UserDefaults.standard.string(forKey: "dshApp") ?? "")
        #if targetEnvironment(simulator)
        case "studylayout", "visualquestion", "historyprobe":
            guard TimelineFixture.visualRun != nil || HistoryScrollProbe.run != nil else { return }
            Task {
                guard await engineReady(), let workspace else { return }
                launched()
                newConversation(in: workspace)
            }
        case "officepreview":
            guard OfficePreviewCheck.path != nil else { return }
            Task {
                guard await engineReady(), let workspace else { return }
                officePreviewSession = try? await app.createSession(in: workspace)
            }
        #endif
        // The call screen over whatever is open, without a conversation behind it (`call` is a real one).
        case "callscreen":
            Task {
                try? await Task.sleep(for: .seconds(2))
                CallCenter.shared.start(sessionId: "call-screen-check", botId: nil, title: String(localized: "语音通话"), app: app)
            }
        // The call's ring of ticks moving with a recorded voice, without a call.
        case "calldial": sheet = .callDial
        default: break
        }
    }
    #endif

    /// What a sheet of the shell shows.
    @ViewBuilder
    private func page(of sheet: Sheet) -> some View {
        switch sheet {
        case .settings: SettingsView()
        // 探索 → 模型设置: from the iPad's sidebar before iOS 18, and wherever a conversation needs a credential.
        case .modelSettings: SheetStack { ModelSettingsPage() }.settingsStyle()
        // Pages 设置 also holds look the same opened from here: the system's lists.
        case .plugins: SheetStack { PluginsView() }.environment(\.systemLists, true)
        case .store: SheetStack { PluginStoreView() }
        case .schedules: SheetStack { SchedulesView(openSession: open(session:)) }.environment(\.systemLists, true)
        case .signIn: SignInSheet()
        case .cordis: CordisPanelView(currentSession: selection)
        case .share: SheetStack { ShareAppPage() }
        case .watch: SheetStack { WatchSetupPage() }
        case .capabilities: SheetStack { NativeCapabilitiesView() }.environment(\.systemLists, true)
        // The services ordinary conversations and Bots both reach; the Bot team's settings hold the same page.
        case .connectors: SheetStack { BotConnectorsPage() }.settingsStyle()
        case .phoneControl: SheetStack { PhoneControlView() }.environment(\.systemLists, true)
        case .remote: SheetStack { RemoteControlPage() }.environment(\.systemLists, true)
        case .callDial:
            #if DEBUG
            CallDialDemo()
            #else
            EmptyView()
            #endif
        case .fishPocket: SheetStack { FishPocketPage() }
        // 探索 → 模型设置 → DeepSeek 账号, opened from Shortcuts' 查看余额.
        case .deepSeekAccount: SheetStack { AccountPage() }.settingsStyle()
        case .miniApps: SheetStack { MiniAppsPage() }
        // 活动 from the sidebar (an iPad before iOS 18); elsewhere it is a tab.
        case .todo: SheetStack { ActivityPage(open: openWork) }
        // 探索 → 模型设置 → 生图, opened straight from a failed image in a conversation.
        case .imageGen: SheetStack { ImageGenSettingsPage() }.settingsStyle()
        case .shortcuts: SheetStack { ShortcutsGuidePage() }
        // The 错题复习 widget (D53).
        case .mistakeReview: SheetStack { QuizReviewPage() }
        case .dataExport: SheetStack { DataExportPage() }.environment(\.systemLists, true)
        }
    }

    var body: some View {
        shell
        #if DEBUG && targetEnvironment(simulator)
        .sheet(isPresented: Binding(get: { officePreviewSession != nil }, set: { if !$0 { officePreviewSession = nil } })) {
            if let sessionId = officePreviewSession, let path = OfficePreviewCheck.path {
                FilePreviewSheet(scope: FileLinkScope(sessionId: sessionId, root: nil), path: path)
            }
        }
        #endif
        .sheet(item: $sheet) { page(of: $0).sheetNotices() }
        .sheet(item: $onboarding, onDismiss: onboardingDismissed) { step in
            switch step {
            case .signIn(let ref, let autoStart):
                SignInSheet(
                    autoStart: autoStart,
                    addAPIKey: { keyEditorRef = ref },
                    useFishPocket: fishPocketOption
                )
            case .key(let ref):
                OnboardingKeySheet(ref: ref) { onboarding = nil }
            }
        }
        .sheet(item: Binding(get: { DeskPetLibrary.shared.preview }, set: { DeskPetLibrary.shared.preview = $0 })) { pet in
            SheetStack { DeskPetPreview(pet: pet, onRevise: reviseDeskPet) }.sheetNotices()
        }
        .sheet(item: Binding(get: { DeskPetLibrary.shared.importPreview }, set: { DeskPetLibrary.shared.importPreview = $0 })) { preview in
            SheetStack { DeskPetImportPreview(preview: preview) }.sheetNotices()
        }
        .sheet(item: $whatsNew) { WhatsNewSheet(release: $0) }
        .modifier(ShellDialogs())
        .overlay { ShellNotices() }
        .overlay {
            if supportDialog {
                SupportDialog(
                    rate: { settleSupport { openURL(AppLinks.appStoreReview) } },
                    share: { settleSupport { sheet = .share } },
                    // The card stays up: they may come back to rate.
                    repository: { Haptics.tap(); openURL(AppLinks.repository) },
                    later: { supportDialog = false }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .animation(.snappy, value: supportDialog)
        // The Fish Pocket packs, opened from a conversation's out-of-balance card (QuotaNotice).
        .sheet(isPresented: Binding(get: { app.fishPocket.quotaPrompt }, set: { app.fishPocket.quotaPrompt = $0 })) {
            FishPocketTopUpSheet().sheetNotices()
        }
        .alert("引擎起来了", isPresented: Binding(get: { recovered != nil }, set: { if !$0 { recovered = nil } })) {
            if recovered?.contains(where: { $0.action == "safe-mode" && !($0.disabled ?? []).isEmpty }) == true {
                Button("去插件页") { sheet = .plugins }
            }
            Button("好", role: .cancel) {}
        } message: {
            Text((recovered ?? []).map(EngineRepair.report).filter { !$0.isEmpty }.joined(separator: "\n\n"))
        }
        .onChange(of: app.lastError) { _, error in if error != nil { Haptics.error() } }
        .alert("出错了", isPresented: Binding(get: { app.lastError != nil }, set: { if !$0 { app.lastError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(app.lastError ?? "")
        }
        .environment(\.openSession, OpenSessionAction(openSessionBox) { open(session: $0) })
        // This window's own: its pages' docks report here and its notices read here.
        .environment(docks)
    }

    // MARK: Credentials

    /// Without a reference (the official route is off) the key lives in settings, and signing in is all that is left.
    private func openCredentials(_ step: AppModel.CredentialStep) async {
        #if DEBUG && targetEnvironment(simulator)
        // The offline visual and history fixtures are synthetic sessions, not a sign-in flow.
        // Keep ordinary Debug routes, explicit sign-in and every release build unchanged.
        if TimelineFixture.visualRun != nil || HistoryScrollProbe.run != nil, case .start = step { return }
        #endif
        sheet = nil
        if case .settings = step { sheet = .modelSettings; return }
        if case .fishPocket = step { sheet = .fishPocket; return }
        if case .imageGen = step { sheet = .imageGen; return }
        guard let ref = await app.officialKeyRef() else {
            if case .officialKey = step { sheet = .modelSettings } else { sheet = .signIn }
            return
        }
        switch step {
        case .start, .signIn:
            if case .signIn = step { onboarding = .signIn(ref: ref, autoStart: true) } else { onboarding = .signIn(ref: ref) }
        case .officialKey:
            onboarding = .key(ref: ref)
        case .settings, .fishPocket, .imageGen:
            break
        }
    }

    /// The sign-in sheet's Fish Pocket way in, when this build has the service.
    private var fishPocketOption: (() -> Void)? {
        guard app.fishPocket.available else { return nil }
        return { fishPocketAfterOnboarding = true }
    }

    /// 「添加 API Key」 in the sign-in sheet hands over to the key editor once that sheet is gone.
    private func onboardingDismissed() {
        if fishPocketAfterOnboarding {
            fishPocketAfterOnboarding = false
            sheet = .fishPocket
            return
        }
        guard let ref = keyEditorRef else { return }
        keyEditorRef = nil
        onboarding = .key(ref: ref)
    }

    // MARK: Layouts

    private var split: some View {
        NavigationSplitView(columnVisibility: sidebarOnScreen) {
            // A width that follows the fold hangs the split view, on the one layout pass where
            // the window has turned and the width has not. These fit every pose. The width
            // measured inside them (`ListWidth`).
            drawer.modifier(ListWidth { rooms.sidebar.list = $0 })
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 360)
                .toolbar(.hidden, for: .navigationBar)
                .modifier(SidebarToggle(system: systemSidebarButton))
        } detail: {
            Group {
                if storeOpen {
                    NavigationStack { PluginStoreView(openSidebar: hideSidebar) }
                } else if botOpen {
                    DetailPath(path: $botPath) { botStackInSplit(path: $0) }
                } else {
                    NavigationStack { conversation(openDrawer: hideSidebar) }
                }
            }
            .modifier(PastTheFold())
            // Every conversation in the detail, a Bot's chat too, can ask for the sidebar's room.
            .environment(\.splitSidebar, sidebarForWorkbench())
        }
        // Side by side wherever both fit. Where they do not, the system keeps the sidebar
        // away and its button slides it over the conversation.
        .navigationSplitViewStyle(.balanced)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rooms.sidebar.split = $0 }
        .onChange(of: sidebar) { listMoved($0, $1, $sidebarList, room: settledRooms.sidebar) }
        // This layout stays while the window is drawn narrow out of sight (`settledWidth`), and the
        // split view has to stay as it is too. Following the window, it folds into one column and
        // opens again, and in between a page pushed in its detail is laid out without the
        // environment from outside its stack: with a Bot's chat or a plugin's page open, the app
        // crashed in the background (no `AppModel`), and a page that got through that came back
        // without its toolbar. It keeps its width as well: squeezed beside the sidebar, a pushed
        // page came back with the title gone from its back button.
        .environment(\.horizontalSizeClass, .regular)
        .frame(minWidth: scenePhase == .background ? widthOnLeaving : nil)
        // With one kind of path in the detail (`botStackInSplit`), the split view keeps the pages
        // links pushed as one stack takes another's place: a plugin's page stayed over the Bot
        // list, a file from the workbench over the conversation a Bot's chat was left for. They go
        // with the stack they were pushed on.
        .onChange(of: storeOpen ? 0 : botOpen ? 1 : 2) { SplitDetail.popToRoot() }
    }

    /// The sidebar, as the split view is given it. Kept wide while the window is drawn narrow out
    /// of sight, the split view brings back a sidebar that was away (for the workbench) and says
    /// so. That is not followed: back on screen, the sidebar is away as it was left.
    private var sidebarOnScreen: Binding<NavigationSplitViewVisibility> {
        Binding(get: { sidebar }, set: { if scenePhase != .background { sidebar = $0 } })
    }

    /// Whether the system's sidebar button stays. From iOS 27.1 it has to: removed, a split
    /// view too narrow for both columns (iPhone Duo open and held upright) has no way to put
    /// the sidebar away, and its layout never settles: the app hangs there and on the next
    /// rotation. Before that there is no such device, and the system's button cannot be
    /// counted on: with the sidebar away, iPadOS 26 shows none in the conversation's bar.
    private var systemSidebarButton: Bool {
        if #available(iOS 27.1, *) { true } else { false }
    }

    /// Our button puts a shown sidebar away. Where the system's button stays, a hidden one
    /// comes back with it, in the same place in the bar: one of the two at a time. Elsewhere
    /// ours does both.
    private var hideSidebar: (() -> Void)? {
        systemSidebarButton && sidebar == .detailOnly ? nil : toggleSidebar
    }

    private var windowCommands: WindowCommands {
        WindowCommands(
            windowCommandsBox,
            newConversation: {
                sheet = nil
                storeOpen = false
                newConversation(in: workspace)
                setDrawer(false)
            },
            newWindow: supportsMultipleWindows ? { openWindow(id: DshIOSApp.window) } : nil,
            search: {
                sheet = nil
                if usesTabs {
                    // Search is the 会话 tab's own field: over the list where the list is under the
                    // conversation, beside it where it is wide (the conversation stays).
                    tab = .sessions
                    if sessionsSideBySide {
                        withAnimation { sessionsColumns = .all }
                    } else {
                        sessionsPath.removeAll()
                        compactChatPath.removeAll()
                    }
                    searchRequest += 1
                    return
                }
                if layoutWidth == .regular { withAnimation { sidebar = .all } } else { setDrawer(true) }
                searchRequest += 1
            },
            toggleSidebar: toggleSidebar,
            openSettings: { sheet = .settings }
        )
    }

    private func toggleSidebar() {
        // On the tab bar the 会话 tab's list, or the Bot tab's, where it is beside the chat.
        if usesTabs {
            if sessionsSideBySide, tab == .sessions { toggleSessionsList() }
            if sessionsSideBySide, tab == .bot { toggleBotList() }
            return
        }
        if layoutWidth == .regular {
            withAnimation { sidebar = sidebar == .detailOnly ? .all : .detailOnly }
        } else {
            setDrawer(!drawerOpen)
        }
    }

    // MARK: Room for the workbench

    /// The rooms as they stand on screen (`roomsOnLeaving`).
    private var settledRooms: SplitRooms { roomsOnLeaving ?? rooms }

    /// The sidebar of an iPad before iOS 18, as the conversations in its detail reach it, those
    /// pushed on the Bot list too (`botList`).
    private func sidebarForWorkbench(toggle: (() -> Void)? = nil) -> SplitSidebar {
        SplitSidebar(makeRoom: { makeRoom($sidebar, $sidebarList) }, giveRoomBack: { giveRoomBack($sidebar, $sidebarList) },
                     toggle: toggle, listBack: sidebarList.back, resized: sidebarList.resized, fit: settledRooms.sidebar.fit)
    }

    /// The list makes way for the workbench beside the conversation (`SplitSidebar.makeRoom`): lent,
    /// not put away by the user, it comes back with `giveRoomBack`.
    private func makeRoom(_ columns: Binding<NavigationSplitViewVisibility>, _ list: Binding<LentList>) {
        guard columns.wrappedValue != .detailOnly else { return }
        list.wrappedValue.lent = true
        withAnimation { columns.wrappedValue = .detailOnly }
    }

    /// The workbench closed, or there is room for both again: a list that made way for it comes
    /// back. One the user put away stays away.
    private func giveRoomBack(_ columns: Binding<NavigationSplitViewVisibility>, _ list: Binding<LentList>) {
        guard list.wrappedValue.lent else { return }
        list.wrappedValue.lent = false
        guard columns.wrappedValue == .detailOnly else { return }
        list.wrappedValue.returning = true
        withAnimation { columns.wrappedValue = .all }
    }

    /// The list shown or hidden, however it was (its button, a swipe from the edge, the tab bar's
    /// sidebar folding off it, `giveRoomBack`, the system as the window turns). Brought back by the
    /// user where the workbench beside the conversation needs its room, the workbench gives way
    /// (`SplitSidebar.listBack`): kept open, the conversation was squeezed to a strip with its start
    /// cut off and the workbench pushed off the window's edge, and from iOS 26 the inspector lay
    /// over the conversation.
    ///
    /// iPadOS 18 brings the list back by itself as the window turns either way, once the window has
    /// its new width and before the split view's is measured. That is not the user: nothing gives
    /// way, and once the split view has its width the conversation puts its rule to it again
    /// (`SplitSidebar.resized`), so the list makes way again if it still has to. Taken for the
    /// user's, the workbench closed at every turn. Told apart there and then, not by waiting for the
    /// split view's width: the user's own has the workbench close at once, as the list comes,
    /// and on iPadOS 17 a list that came while the workbench was still there did not stay on screen.
    private func listMoved(_ old: NavigationSplitViewVisibility, _ new: NavigationSplitViewVisibility, _ list: Binding<LentList>, room: WorkbenchRoom) {
        let returning = list.wrappedValue.returning
        list.wrappedValue.returning = false
        guard old == .detailOnly, new != .detailOnly, !returning else { return }
        if Date.now.timeIntervalSince(windowResized) < 0.5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { list.wrappedValue.resized += 1 }
            return
        }
        list.wrappedValue.lent = false
        if room.fit != .besideList { list.wrappedValue.back += 1 }
    }

    private var drawerLayout: some View {
        GeometryReader { geometry in
            let width = min(326, geometry.size.width - 64)
            // Closed, the drawer has to clear the leading safe area too: in landscape that strip
            // (the camera's side) is on screen, and the drawer's edge would show in it.
            let travel = width + geometry.safeAreaInsets.leading
            let progress = min(1, max(0, (drawerOpen ? 1 : 0) + drag / width))
            ZStack(alignment: .leading) {
                Group {
                    if botOpen {
                        botStack(openDrawer: { setDrawer(true) })
                    } else {
                        NavigationStack { conversation(openDrawer: { setDrawer(true) }) }
                    }
                }
                .accessibilityHidden(drawerOpen)
                Palette.scrim
                    .opacity(progress)
                    .ignoresSafeArea()
                    .allowsHitTesting(progress > 0)
                    .onTapGesture { setDrawer(false) }
                    .accessibilityLabel("关闭侧边栏")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHidden(!drawerOpen)
                drawer
                    .frame(width: width)
                    .offset(x: (progress - 1) * travel)
                    .accessibilityHidden(!drawerOpen)
            }
            .background {
                DrawerEdgePan(enabled: !drawerOpen) { translation in
                    if drag == 0 { dismissKeyboard() }
                    drag = max(0, translation)
                } ended: { predicted in
                    settleDrawer(predicted: predicted, width: width)
                }
            }
            // A leftward swipe closes, from the dimmed side or anywhere in the drawer but a session
            // row (there it reveals the row's actions). It follows the finger and settles by distance
            // or speed. A recogniser that only begins sideways, not a drag gesture on this view: that
            // one ran through every scroll of the session list, and redrew this view as each began and ended.
            .background {
                DrawerClosePan(enabled: drawerOpen) { start in
                    start.x > width || !rowFrames.hasRow(atY: start.y)
                } changed: { translation in
                    drag = min(0, translation)
                } ended: { predicted in
                    if predicted == 0, drag != 0 {
                        withAnimation(.snappy(duration: 0.25)) { drag = 0 }
                    } else {
                        settleDrawer(predicted: predicted, width: width)
                    }
                }
            }
        }
    }

    private func settleDrawer(predicted: CGFloat, width: CGFloat) {
        guard drag != 0 else { return }
        let open = drawerOpen ? predicted > -width / 2 : predicted > width / 2
        if open != drawerOpen { Haptics.select() }
        withAnimation(.snappy(duration: 0.25)) {
            drawerOpen = open
            drag = 0
        }
    }

    /// Show `id` from wherever it was asked for: over a sheet it closes first.
    private func open(session id: String) {
        sheet = nil
        botOpen = false
        selection = id
        if usesTabs { showInTabs(id) }
        setDrawer(false)
    }

    /// 继续修改: back to the conversation whose agent made the pet (`desk-pet add`), where its
    /// file is. The user says what to change; the agent installs the new version over this one.
    private func reviseDeskPet(_ origin: StoredDeskPet.CreationOrigin) {
        guard app.sessions[origin.sessionId] != nil else {
            app.showToast(String(localized: "原会话已不可用。可从桌宠设置重新创建。"), tone: .warning)
            return
        }
        DeskPetLibrary.shared.preview = nil
        app.pendingFocus.insert(origin.sessionId)
        open(session: origin.sessionId)
    }

    /// A row of the 活动 tab: the conversation, or the Bot's chat or the group it belongs to.
    private func openWork(_ place: RunningWork.Place) {
        switch place {
        case .session(let id): open(session: id)
        case .bot(let id): sheet = nil; openBots([.bot(id)])
        case .room(let id): sheet = nil; openBots([.room(id)])
        }
    }

    /// 插件, from the sidebar or the new conversation page.
    private func openPlugins() {
        setDrawer(false)
        if usesTabs {
            sheet = nil
            if usesCompactChatHost { compactChatPath.removeAll() }
            tab = .explore
            if explorePath.last != .plugins { explorePath = [.plugins] }
        } else if layoutWidth == .regular { storeOpen = true } else { sheet = .store }
    }

    /// Mini Apps: a page of 探索 with the tab bar, a sheet over the iPad's sidebar before iOS 18.
    private func openMiniApps() {
        if usesTabs {
            sheet = nil
            if usesCompactChatHost { compactChatPath.removeAll() }
            tab = .explore
            if explorePath.last != .miniApps { explorePath = [.miniApps] }
        } else { sheet = .miniApps }
    }

    private func setDrawer(_ open: Bool) {
        if open { dismissKeyboard() }
        withAnimation(.snappy(duration: 0.25)) { drawerOpen = open }
    }

    private var drawer: some View { drawer(.sidebar) }

    private func drawer(_ style: DrawerView.Style) -> some View {
        DrawerView(
            selection: selection,
            workspace: workspace,
            rowFrames: rowFrames,
            pluginsSelected: storeOpen,
            // On the tab bar the Bot pages are a tab of their own: the 会话 tab still shows it.
            selectionShown: usesTabs || (!storeOpen && !botOpen),
            select: { id in storeOpen = false; botOpen = false; selection = id; if usesTabs { showInTabs(id) }; setDrawer(false) },
            newConversation: { workspace in storeOpen = false; botOpen = false; if workspaceId != workspace.id { workspaceId = workspace.id }; newConversation(in: workspace); setDrawer(false) },
            openSettings: { sheet = .settings },
            openSchedules: { sheet = .schedules },
            openCordis: { sheet = .cordis },
            openSignIn: { sheet = .signIn },
            searchRequest: searchRequest,
            openInWindow: supportsMultipleWindows ? { openWindow(id: DshIOSApp.window, value: SessionWindow(session: $0)) } : nil,
            style: style,
            onReviseDeskPet: reviseDeskPet
        )
    }

    // MARK: Tab bar

    /// The layout from iOS 18 on wide screens (side-by-side split views inside the adaptable tab bar).
    @available(iOS 18.0, *)
    private var tabLayout: some View {
        TabView(selection: $tab) {
            Tab(value: HomeTab.sessions) {
                sessionsSplit.tabBarEdgeForNotices()
            } label: {
                tabLabel(Text(DrawerView.sessionsTitle), "fp.message", custom: true)
            }
            .badge(badges.waiting)
            Tab(value: HomeTab.bot) {
                botSplit.tabBarEdgeForNotices()
            } label: {
                tabLabel(Text(verbatim: "Bot"), "fp.bot", custom: true)
            }
            .badge(badges.botPending)
            // 活动: what keeps the app running off screen, and why (BackgroundWork.swift).
            Tab(value: HomeTab.todo) {
                NavigationStack { ActivityPage(asTab: true, open: openWork) }.tabBarEdgeForNotices()
            } label: {
                tabLabel(Text(ActivityPage.title), "fp.todo", custom: true)
            }
            Tab(value: HomeTab.explore) {
                ExploreTabView(path: $explorePath, onReviseDeskPet: reviseDeskPet).tabBarEdgeForNotices()
            } label: {
                tabLabel(Text("探索"), "square.grid.2x2")
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .background(TabBarAppearanceFollower())
        .background(SidebarFocusFill())
        // iPhone Duo open keeps a column at its trailing edge for the bar buttons and the tab bar. The
        // system settles what goes there when the tab view is made: made folded, then opened, the
        // buttons of the conversation beside the list never show. Made again at each fold, it holds
        // everything that counts outside it (the tab, each tab's path, the conversation, which
        // workbenches are open).
        .id(ThisDevice.isDuo ? layoutWidth : nil)
        .environment(\.openWorkbenches, ThisDevice.isDuo ? openWorkbenches : nil)
    }

    /// Single-column phone layout from iOS 18, hosted as the root of `CompactChatHost` so pushed
    /// conversations, Bot chats and groups slide over the entire tab bar 1:1 with the swipe gesture.
    @available(iOS 18.0, *)
    private var compactTabLayout: some View {
        TabView(selection: $tab) {
            Tab(value: HomeTab.sessions) {
                NavigationStack { drawer(.sessions).tabBarEdgeForNotices() }
            } label: {
                tabLabel(Text(DrawerView.sessionsTitle), "fp.message", custom: true)
            }
            .badge(badges.waiting)
            Tab(value: HomeTab.bot) {
                NavigationStack {
                    BotHomeView(openDrawer: nil, open: { openCompactBot($0) }, externalPush: true)
                        .tabBarEdgeForNotices()
                }
            } label: {
                tabLabel(Text(verbatim: "Bot"), "fp.bot", custom: true)
            }
            .badge(badges.botPending)
            // 活动: what keeps the app running off screen, and why (BackgroundWork.swift).
            Tab(value: HomeTab.todo) {
                NavigationStack { ActivityPage(asTab: true, open: openWork) }.tabBarEdgeForNotices()
            } label: {
                tabLabel(Text(ActivityPage.title), "fp.todo", custom: true)
            }
            Tab(value: HomeTab.explore) {
                ExploreTabView(path: $explorePath, onReviseDeskPet: reviseDeskPet).tabBarEdgeForNotices()
            } label: {
                tabLabel(Text("探索"), "square.grid.2x2")
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .background(TabBarAppearanceFollower())
        .id(ThisDevice.isDuo ? layoutWidth : nil)
    }

    /// The iPhone's layout before iOS 18 when wide (landscape large phones): split views inside tabs.
    private var phoneTabLayout: some View {
        TabView(selection: $tab) {
            sessionsSplit.tabBarEdgeForNotices()
                .tabItem { tabLabel(Text(DrawerView.sessionsTitle), "fp.message", custom: true) }
                .tag(HomeTab.sessions)
                .badge(badges.waiting)
            botSplit.tabBarEdgeForNotices()
                .tabItem { tabLabel(Text(verbatim: "Bot"), "fp.bot", custom: true) }
                .tag(HomeTab.bot)
                .badge(badges.botPending)
            NavigationStack { ActivityPage(asTab: true, open: openWork) }
                .tabBarEdgeForNotices()
                .tabItem { tabLabel(Text(ActivityPage.title), "fp.todo", custom: true) }
                .tag(HomeTab.todo)
            ExploreTabView(path: $explorePath, onReviseDeskPet: reviseDeskPet)
                .tabBarEdgeForNotices()
                .tabItem { tabLabel(Text("探索"), "square.grid.2x2") }
                .tag(HomeTab.explore)
        }
    }

    /// The iPhone's single-column layout before iOS 18, hosted inside `CompactChatHost`.
    private var compactPhoneTabLayout: some View {
        TabView(selection: $tab) {
            NavigationStack { drawer(.sessions).tabBarEdgeForNotices() }
                .tabItem { tabLabel(Text(DrawerView.sessionsTitle), "fp.message", custom: true) }
                .tag(HomeTab.sessions)
                .badge(badges.waiting)
            NavigationStack {
                BotHomeView(openDrawer: nil, open: { openCompactBot($0) }, externalPush: true)
                    .tabBarEdgeForNotices()
            }
            .tabItem { tabLabel(Text(verbatim: "Bot"), "fp.bot", custom: true) }
            .tag(HomeTab.bot)
            .badge(badges.botPending)
            NavigationStack { ActivityPage(asTab: true, open: openWork) }
                .tabBarEdgeForNotices()
                .tabItem { tabLabel(Text(ActivityPage.title), "fp.todo", custom: true) }
                .tag(HomeTab.todo)
            ExploreTabView(path: $explorePath, onReviseDeskPet: reviseDeskPet)
                .tabBarEdgeForNotices()
                .tabItem { tabLabel(Text("探索"), "square.grid.2x2") }
                .tag(HomeTab.explore)
        }
    }

    /// The 会话 tab where it is narrow: the list, with the conversation pushed over it.
    private var sessionsStack: some View {
        NavigationStack(path: $sessionsPath) {
            drawer(.sessions)
                .navigationDestination(for: DrawerView.Route.self) { route in
                    switch route {
                    case .conversation: if let pushedSession { pushedConversation(pushedSession) }
                    }
                }
        }
    }

    /// Wraps the single-column phone `TabView` in a native UIKit `UINavigationController` so
    /// chats push over the tab bar and interactive swipe-back slides the tab bar back with 0ms delay.
    private func compactTabHost<Tabs: View>(_ tabs: Tabs) -> some View {
        let openSession = OpenSessionAction(openSessionBox) { open(session: $0) }
        return CompactChatHost(
            path: $compactChatPath,
            root: tabs
                .environment(app)
                .environmentObject(NodeEngine.shared)
                .environment(docks)
                .environment(\.openSession, openSession)
                .toggleStyle(.appSwitch)
                .inkTint(),
            destination: { route in
                compactChatDestination(route)
                    .environment(app)
                    .environmentObject(NodeEngine.shared)
                    .environment(docks)
                    .environment(\.openSession, openSession)
                    .toggleStyle(.appSwitch)
                    .inkTint()
            }
        )
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func compactChatDestination(_ route: CompactChatRoute) -> some View {
        switch route {
        case .session(let id):
            pushedConversation(id)
        case .bot(let botRoute):
            botPage(botRoute)
                .environment(\.workbenchInSheet, usesTabs && ThisDevice.isDuo)
        }
    }

    private func openCompactBot(_ route: BotRoute) {
        botOpen = true
        tab = .bot
        botPath = [route]
        compactChatPath = [.bot(route)]
    }

    /// The 会话 tab where it is wide: the list beside the conversation, which is always there, as the
    /// split view's: with none selected (at launch, after archiving) a blank one opens.
    private var sessionsSplit: some View {
        NavigationSplitView(columnVisibility: $sessionsColumns) {
            // Nothing in this column pushes: a link here went to the conversation's column, with no
            // way back (#284), and a stack of the column's own put the system's sidebar button in
            // the list's bar for good on iPadOS 18. 「已归档」 is in 设置 for that.
            drawer(.sessions)
            // Widths as the split view's (`split`): a width that follows the fold hangs it. The
            // width measured inside them (`ListWidth`).
            .modifier(ListWidth { rooms.sessions.list = $0 })
            .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 360)
            .modifier(SidebarToggle(system: systemSidebarButton))
            .modifier(BelowFloatingTabBar())
        } detail: {
            NavigationStack {
                if let selection { pushedConversation(selection) } else { conversation(openDrawer: nil) }
            }
            .modifier(PastTheFold())
            .modifier(BelowFloatingTabBar())
            // The list's button where the system's cannot be counted on (`systemSidebarButton`), and
            // room for the workbench.
            .environment(\.splitSidebar, SplitSidebar(
                makeRoom: { makeRoom($sessionsColumns, $sessionsList) }, giveRoomBack: { giveRoomBack($sessionsColumns, $sessionsList) },
                toggle: sessionsListToggle, listBack: sessionsList.back, resized: sessionsList.resized, fit: settledRooms.sessions.fit))
        }
        .navigationSplitViewStyle(.balanced)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rooms.sessions.split = $0 }
        // This is the layout while the width on screen is regular (`settledWidth`), and the split
        // view stays as it is while the window is drawn narrow out of sight, as the one before
        // iOS 18 does (`split`). Following the window, it folds into one column and opens again:
        // on iPadOS 18 the list then came back with an empty bar, its buttons and search field
        // gone until the next launch, and on iPhone Duo it came back put away.
        .environment(\.horizontalSizeClass, .regular)
        // As the sidebar's (`split`); also when the tab bar's sidebar folds off it.
        .onChange(of: sessionsColumns) { listMoved($0, $1, $sessionsList, room: settledRooms.sessions) }
        // Only while this tab is in front: a conversation archived from another one does not pull it here.
        .task(id: selection == nil && !app.workspaces.isEmpty && tab == .sessions) {
            if selection == nil, !app.workspaces.isEmpty, tab == .sessions { newConversation(in: workspace) }
        }
    }

    /// The 会话 tab's list button in the conversation's bar, where the system's is removed
    /// (`systemSidebarButton`). From iOS 27.1 the system's is there, beside the list's own buttons
    /// and in the conversation's bar once the list is away: a second one would say the same.
    private var sessionsListToggle: (() -> Void)? {
        systemSidebarButton ? nil : toggleSessionsList
    }

    private func toggleSessionsList() {
        if TabSidebar.foldOffList() {
            withAnimation { sessionsColumns = .all }
            return
        }
        withAnimation { sessionsColumns = sessionsColumns == .detailOnly ? .all : .detailOnly }
    }

    /// A tab's icon, outlined whether or not it is the one in front: left alone the system fills
    /// every icon that has a filled form, so it is told not to. On a phone the bar shows the icon
    /// alone, the name only to VoiceOver; an iPad keeps the name, which its tab bar at the top and
    /// its sidebar show as the tab itself. `custom` is one of our own symbols in the asset catalog
    /// (Symbols, drawn by `scripts/draw-tab-symbols.swift`), which follows weight and size like a
    /// system one.
    @ViewBuilder
    private func tabLabel(_ title: Text, _ symbol: String, custom: Bool = false) -> some View {
        let icon = (custom ? Image(symbol) : Image(systemName: symbol))
        if UIDevice.current.userInterfaceIdiom == .phone {
            icon
                .environment(\.symbolVariants, .none)
                .accessibilityLabel(title)
        } else {
            Label { title } icon: { icon }
                .environment(\.symbolVariants, .none)
        }
    }

    /// A conversation on the 会话 tab's stack. Back is the system's; there is no drawer to open.
    @ViewBuilder
    private func pushedConversation(_ id: String) -> some View {
        if let remote = RemoteStore.sessionId(of: id) {
            RemoteConversationView(sessionId: remote, selection: $selection, openDrawer: nil)
                .id(id)
        } else {
            ConversationView(sessionId: id, selection: $selection, openDrawer: nil, switchWorkspace: { workspace in
                if workspaceId != workspace.id { workspaceId = workspace.id }
                newConversation(in: workspace)
            })
            .id(id)
        }
    }

    /// The session on screen: a Bot's chat or a group when the Bot pages are open, else the conversation.
    private var onScreen: String? {
        guard botOpen else { return selection }
        switch botPath.last {
        case .bot(let id): return app.botTeam.bot(id)?.sessionId ?? "bot:\(id)"
        case .room(let id): return app.botTeam.room(id)?.sessionId ?? "room:\(id)"
        case nil: return "bots"
        }
    }

    /// The Bot's chat or the group on screen (`BotModel.visibleChat`). Kept from here, as
    /// `currentSession` is, and not by the pages as they come and go: opening an iPhone Duo
    /// rebuilds them, and what they kept was lost on the way.
    private var shownBotChat: String? {
        guard botOpen else { return nil }
        switch botPath.last {
        case .bot(let id)?, .room(let id)?: return id
        case nil: return nil
        }
    }

    /// The Bot list, with a Bot's chat or a group pushed on it.
    private func botStack(openDrawer: (() -> Void)?) -> some View {
        NavigationStack(path: $botPath) { botList(openDrawer: openDrawer, path: $botPath) }
    }

    /// The same in the split view's detail (an iPad before iOS 18). `path` is `botPath` as the
    /// detail hands it over (`DetailPath`), and the stack is given it as a `NavigationPath`, the
    /// kind of path the two stacks it shares the detail with have. The split view takes the three
    /// for one stack and compares their paths as one follows another: with this one's an array of
    /// `BotRoute` it crashed there (`comparisonTypeMismatch`) whenever the Bot list was updated
    /// once more in the update it left in, as it is on the way to another conversation
    /// (`AppModel.currentSession` is set, and the list shows what is unread).
    private func botStackInSplit(path: Binding<[BotRoute]>) -> some View {
        NavigationStack(path: BotRoute.erased(path)) { botList(openDrawer: hideSidebar, path: path) }
    }

    private func botList(openDrawer: (() -> Void)?, path: Binding<[BotRoute]>) -> some View {
        BotHomeView(openDrawer: openDrawer, open: { path.wrappedValue = [$0] })
            .navigationDestination(for: BotRoute.self) { route in
                botPage(route)
                    // Set here as well: what the split view sets does not reach a pushed page. A pushed
                    // chat has a back button where the conversation has its sidebar button, so the
                    // sidebar's goes beside it. On the tab bar there is no sidebar: no button for one.
                    .environment(\.splitSidebar, sidebarForWorkbench(toggle: !usesTabs && layoutWidth == .regular ? hideSidebar : nil))
                    // iPhone Duo open: no inspector on a pushed chat (see `workbenchInSheet`).
                    .environment(\.workbenchInSheet, usesTabs && ThisDevice.isDuo)
            }
    }

    /// The Bot tab where it is wide, as the 会话 tab: the list beside the chat. The first route on
    /// `botPath` is the one picked in the list; what a link pushes from there goes over it.
    private var botSplit: some View {
        NavigationSplitView(columnVisibility: $botColumns) {
            BotHomeView(openDrawer: nil, selection: Binding(get: { botPath.first }, set: { route in botPath = route.map { [$0] } ?? [] }), open: { botPath = [$0] })
                // Widths as the split view's (`split`): a width that follows the fold hangs it. The
                // width measured inside them (`ListWidth`).
                .modifier(ListWidth { rooms.bots.list = $0 })
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 360)
                .modifier(SidebarToggle(system: systemSidebarButton))
                .modifier(BelowFloatingTabBar())
        } detail: {
            DetailPath(path: Binding(get: { Array(botPath.dropFirst()) }, set: { botPath = Array(botPath.prefix(1)) + $0 })) { path in
                NavigationStack(path: path) {
                    Group {
                        if let route = botPath.first {
                            botPage(route).id(route)
                        } else {
                            Text("选一个 Bot 或群聊")
                                .font(.subheadline)
                                .foregroundStyle(Palette.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Palette.background)
                        }
                    }
                    .navigationDestination(for: BotRoute.self) { route in
                        // Pushed over the picked chat: no inspector on iPhone Duo (see `workbenchInSheet`).
                        botPage(route)
                            .environment(\.workbenchInSheet, ThisDevice.isDuo)
                            .environment(\.splitSidebar, botsForWorkbench)
                    }
                }
            }
            .modifier(PastTheFold())
            .modifier(BelowFloatingTabBar())
            // The list's button where the system's cannot be counted on (`systemSidebarButton`), and
            // room for the workbench.
            .environment(\.splitSidebar, botsForWorkbench)
        }
        .navigationSplitViewStyle(.balanced)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rooms.bots.split = $0 }
        // As the 会话 tab's (`sessionsSplit`): not folded while the window is narrow out of sight.
        .environment(\.horizontalSizeClass, .regular)
        .onChange(of: botColumns) { listMoved($0, $1, $botList, room: settledRooms.bots) }
    }

    /// The Bot list, as the chats beside it reach it, those pushed over the picked one too.
    private var botsForWorkbench: SplitSidebar {
        SplitSidebar(makeRoom: { makeRoom($botColumns, $botList) }, giveRoomBack: { giveRoomBack($botColumns, $botList) },
                     toggle: systemSidebarButton ? nil : toggleBotList, listBack: botList.back, resized: botList.resized, fit: settledRooms.bots.fit)
    }

    private func toggleBotList() {
        if TabSidebar.foldOffList() {
            withAnimation { botColumns = .all }
            return
        }
        withAnimation { botColumns = botColumns == .detailOnly ? .all : .detailOnly }
    }

    @ViewBuilder
    private func botPage(_ route: BotRoute) -> some View {
        switch route {
        case .bot(let id): BotChatView(botId: id)
        case .room(let id): BotRoomView(roomId: id)
        }
    }

    @ViewBuilder
    private func conversation(openDrawer: (() -> Void)?) -> some View {
        if let selection, let remote = RemoteStore.sessionId(of: selection) {
            RemoteConversationView(sessionId: remote, selection: $selection, openDrawer: openDrawer)
                .id(selection)
        } else if let selection {
            ConversationView(sessionId: selection, selection: $selection, openDrawer: openDrawer, switchWorkspace: { workspace in
                workspaceId = workspace.id
                newConversation(in: workspace)
            })
            .id(selection)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.background)
                .toolbar { if let openDrawer { ToolbarItem(placement: .topBarLeading) { DrawerButton(action: openDrawer) } } }
        }
    }

    /// `fishpocket://session/<id>` opens the session; `fishpocket://new` a new conversation with the keyboard up,
    /// once the workspaces are known and the launch's own blank conversation is in place.
    private func follow(_ link: DshLink) async {
        // Taken already (by another window, or found waiting as the app came to the front): nothing to do.
        var shared: ShareInbox.Taken?
        if case .share(let id) = link {
            shared = ShareInbox.take(id)
            if shared == nil { return }
        }
        sheet = nil
        storeOpen = false
        setDrawer(false)
        switch link {
        case .session(let id):
            // A computer's session from the lock screen or a widget, after signing out: nothing to open.
            if RemoteStore.sessionId(of: id) != nil, !app.remote.signedIn { return }
            // A Bot's or a group's Session (the Live Activity and the widgets list every running
            // one): its chat on the Bot page, not the plain conversation.
            if RemoteStore.sessionId(of: id) == nil, let route = await teamRoute(of: id) {
                app.botTeam.openRequest = BotOpenRequest(route: route)
                return
            }
            selection = id
            if usesTabs { showInTabs(id) }
        case .new(let workspaceId, let preset, let draft):
            guard await engineReady() else { return }
            let target = workspaceId.flatMap { id in app.workspaces.first { $0.id == id } } ?? workspace
            if let target, self.workspaceId != target.id { self.workspaceId = target.id }
            newConversation(in: target, agentPreset: preset, draft: draft, focus: true)
        case .share:
            if let shared { await receive(shared) }
        case .app(let id):
            MiniAppPresenter.open(id)
        case .web:
            webOpen = true
        case .bot(let id):
            // A cold launch: the team arrives a moment after the engine.
            let deadline = ContinuousClock.now + .seconds(10)
            while app.botTeam.bot(id) == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if app.botTeam.bot(id) != nil {
                app.botTeam.openRequest = BotOpenRequest(route: .bot(id))
            } else {
                app.botTeam.openRequest = BotOpenRequest(route: nil)
                app.showToast(String(localized: "找不到这个 Bot 了"), tone: .warning)
            }
        case .balance:
            sheet = await balancePage()
        case .call:
            CallCenter.shared.expand()
        case .review:
            sheet = .mistakeReview
        }
    }

    /// The Bot chat or group a Session belongs to, nil for one the Bot team does not run.
    /// A cold launch: the team arrives a moment after the engine, so its answer is waited for.
    private func teamRoute(of id: String) async -> BotRoute? {
        let deadline = ContinuousClock.now + .seconds(5)
        while app.botTeam.status == .unknown, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return app.botTeam.route(ofSession: id)
    }

    /// Where 查看余额 goes: the Fish Pocket account when signed in to it, else the DeepSeek account
    /// when signed in to that; with neither, Fish Pocket's page (it signs in and sells credits)
    /// when this build has the service.
    private func balancePage() async -> Sheet {
        guard app.fishPocket.available else { return .deepSeekAccount }
        if app.fishPocket.signedIn { return .fishPocket }
        // A cold launch: the account's state arrives a moment after the engine.
        let deadline = ContinuousClock.now + .seconds(3)
        while app.account.view == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return app.account.signedIn ? .deepSeekAccount : .fishPocket
    }

    /// What another app shared (the share extension): into the composer of the Bot, the group or
    /// the new conversation picked there, keyboard up, nothing sent.
    private func receive(_ shared: ShareInbox.Taken) async {
        let draft = SharedDraft(id: shared.id, text: shared.text, files: shared.files, folder: shared.folder)
        if case .session(let id) = shared.target {
            // A conversation already there (D51). A cold launch: the list arrives a moment after the engine.
            let deadline = ContinuousClock.now + .seconds(10)
            while app.sessions[id] == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if app.sessions[id] != nil, !app.isArchived(id) {
                deliver(draft, to: id)
                launchedUnderBot = false
                botOpen = false
                selection = id
                if usesTabs { showInTabs(id) }
                return
            }
            app.showToast(String(localized: "找不到这个会话了，内容放进了新对话"), tone: .warning)
        }
        if case .bot(let botId) = shared.target {
            // A cold launch: the team arrives a moment after the engine.
            let deadline = ContinuousClock.now + .seconds(10)
            while app.botTeam.bot(botId) == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if let bot = app.botTeam.bot(botId), !bot.sessionId.isEmpty {
                deliver(draft, to: bot.sessionId)
                app.botTeam.openRequest = BotOpenRequest(route: .bot(botId))
                return
            }
            app.showToast(String(localized: "找不到这个 Bot 了，内容放进了新对话"), tone: .warning)
        }
        if case .room(let roomId) = shared.target {
            let deadline = ContinuousClock.now + .seconds(10)
            while app.botTeam.room(roomId) == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if let room = app.botTeam.room(roomId), !room.sessionId.isEmpty {
                deliver(draft, to: room.sessionId)
                app.botTeam.openRequest = BotOpenRequest(route: .room(roomId))
                return
            }
            app.showToast(String(localized: "找不到这个群聊了，内容放进了新对话"), tone: .warning)
        }
        guard await engineReady() else {
            returnShare(draft)
            return
        }
        launchedUnderBot = false
        botOpen = false
        newConversation(in: workspace, share: draft, focus: true)
    }

    /// Text and files waiting for a session's composer, which takes them when it shows.
    private func deliver(_ share: SharedDraft, to id: String) {
        app.enqueueShare(share, for: id)
        app.pendingFocus.insert(id)
    }

    private func returnShare(_ share: SharedDraft) {
        do { try ShareInbox.returnDelivery(share.id, from: share.folder) }
        catch { app.showToast(error.localizedDescription, tone: .warning) }
    }

    /// Until the engine is up to make a conversation: its workspaces known. One asked for as the
    /// app comes up (a link, a share, the Mini Apps bar) waits for them. False, with a word to the
    /// reader, when the engine is not up in time: nothing seen to happen reads as a dead button.
    private func engineReady() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(20)
        while app.workspaces.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard app.workspaces.isEmpty else { return true }
        app.showToast(String(localized: "引擎还没准备好，请稍后再试"), tone: .warning, duration: 5)
        return false
    }

    /// Open a blank conversation in `workspace` (the engine reuses a blank one there).
    /// `quietly`: one the app makes by itself (at launch), which a failure leaves unsaid.
    private func newConversation(in workspace: Workspace?, agentPreset: String? = nil, draft: String? = nil, share: SharedDraft? = nil, prompt: String? = nil, focus: Bool = false, quietly: Bool = false) {
        guard let workspace else {
            if let share { returnShare(share) }
            return
        }
        // One the app makes by itself never takes the place of one the person asked for.
        let mark = quietly ? navigationMark : beginNavigation()
        Task {
            app.sessionStarts += 1
            defer { app.sessionStarts -= 1 }
            await startConversation(in: workspace, mark: mark, agentPreset: agentPreset, draft: draft, share: share, prompt: prompt, focus: focus, quietly: quietly)
        }
    }

    /// The web's `beginNavigation`: a new conversation asked for from now on is the one to show,
    /// and any still on its way gives way to it.
    private func beginNavigation() -> Int {
        navigationMark += 1
        return navigationMark
    }

    /// `mark`: the navigation this conversation is for (`beginNavigation`).
    private func startConversation(in workspace: Workspace, mark: Int, agentPreset: String? = nil, draft: String? = nil, share: SharedDraft? = nil, prompt: String? = nil, focus: Bool = false, quietly: Bool = false) async {
        do {
            // A second ask for the same workspace and preset while one is out joins it
            // (`createSession`): both get the same conversation, and the newer one shows it.
            let id = try await app.createSession(in: workspace, agentPreset: agentPreset)
            if let share { app.enqueueShare(share, for: id) }
            // Gone somewhere else meanwhile, or a newer new conversation asked for: that stands.
            // The session is made all the same (blank, out of the list), and the next 新会话
            // there hands it back.
            guard navigationMark == mark || selection == id else {
                return
            }
            if let draft { app.pendingDrafts[id] = draft }
            if let prompt { app.pendingPrompts[id] = prompt }
            if focus { app.pendingFocus.insert(id) }
            // iOS 17 drops a push made in the update that brings the new blank conversation into
            // the session list (`createSession` adds it): the path holds the conversation and the
            // list stays on screen, so 新对话 seemed to do nothing. A turn later it is shown.
            if #unavailable(iOS 18) { try? await Task.sleep(for: .milliseconds(30)) }
            selection = id
            // The engine may hand back the blank conversation already selected: shown all the same.
            if usesTabs { showInTabs(id) }
        }
        catch {
            if let share { returnShare(share) }
            // Somewhere else by now, or a newer one asked for: this one is no longer what they want.
            guard navigationMark == mark, !quietly else { return }
            app.showToast(String(localized: "新建会话失败：\(error.localizedDescription)"), tone: .warning, duration: 6)
        }
    }
}

/// The tab bar opened into a sidebar (`sidebarAdaptable`, on an iPad).
@MainActor
private enum TabSidebar {
    /// Before iOS 26 the sidebar lies over the window's leading edge and the tab's page is not
    /// made narrower for it: the 会话 or Bot list, the split view's first column, is under it, and
    /// showing or hiding that column changes nothing in sight. Asked for the list there, the
    /// sidebar folds back into the tab bar, which uncovers it. True when it did.
    static func foldOffList() -> Bool {
        guard #available(iOS 18.0, *) else { return false }
        if #available(iOS 26.0, *) { return false }
        guard let tabs = controller, !tabs.sidebar.isHidden else { return false }
        tabs.sidebar.isHidden = true
        return true
    }

    /// The tab bar controller of the window in front: the one whose button was just tapped.
    private static var controller: UITabBarController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var pending = [(windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController].compactMap { $0 }
        while let next = pending.popLast() {
            if let tabs = next as? UITabBarController { return tabs }
            pending.append(contentsOf: next.children)
        }
        return nil
    }
}

/// Last open page persisted to its own file rather than `UserDefaults.standard`:
/// SwiftUI's `@AppStorage` listens to every write to the shared defaults domain, so saving
/// `dsh.lastPlace` on every chat push/pop previously invalidated `RootView`, `MainView`,
/// `DrawerView`, `ConversationView`, and `ChatMoodOrnament` right in the middle of the transition.
@MainActor
private final class PlaceStore {
    static let shared = PlaceStore()

    nonisolated private static let file = EnginePaths.data.appendingPathComponent("last-place.txt")
    private static let legacyKey = "dsh.lastPlace"
    private let disk = DispatchQueue(label: "dsh.place", qos: .utility)
    private var lastWritten: String?

    func read() -> String? {
        if let lastWritten { return lastWritten }
        if let data = disk.sync(execute: { try? Data(contentsOf: Self.file) }),
           let saved = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            lastWritten = saved
            return saved
        }
        // One-time read fallback from legacy UserDefaults without writing back to it.
        if let legacy = UserDefaults.standard.string(forKey: Self.legacyKey), !legacy.isEmpty {
            write(legacy)
            return legacy
        }
        return nil
    }

    func write(_ place: String) {
        guard place != lastWritten else { return }
        lastWritten = place
        let data = Data(place.utf8)
        disk.async {
            try? FileManager.default.createDirectory(at: EnginePaths.data, withIntermediateDirectories: true)
            try? data.write(to: Self.file, options: .atomic)
        }
    }
}

/// A chat destination pushed over the single-column phone `TabView` (`CompactChatHost`).
private enum CompactChatRoute: Hashable {
    case session(String)
    case bot(BotRoute)

    var session: String? {
        if case .session(let id) = self { id } else { nil }
    }

    var bot: BotRoute? {
        if case .bot(let route) = self { route } else { nil }
    }
}

/// Hosts the single-column phone `TabView` as the root of a native UIKit `UINavigationController`
/// with its outer navigation bar hidden on the root tab screen and shown on pushed chats.
/// Because the tab bar stays inside the root view controller, pushing and interactive swipe-back
/// slide the tab bar 1:1 with the list page at 0ms delay—never triggering SwiftUI's post-pop
/// `.toolbarVisibility(.hidden, for: .tabBar)` delay or Liquid Glass pop-in jitter.
private struct CompactChatHost<Root: View, Destination: View>: UIViewControllerRepresentable {
    @Binding var path: [CompactChatRoute]
    let root: Root
    let destination: (CompactChatRoute) -> Destination

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let rootVC = UIHostingController(rootView: root)
        rootVC.view.backgroundColor = UIColor(named: "Background") ?? .systemBackground
        rootVC.navigationItem.title = ""
        rootVC.navigationItem.backButtonDisplayMode = .minimal

        let nav = UINavigationController(rootViewController: rootVC)
        nav.view.backgroundColor = UIColor(named: "Background") ?? .systemBackground
        nav.navigationBar.tintColor = UIColor(named: "Ink") ?? .label
        nav.delegate = context.coordinator
        nav.interactivePopGestureRecognizer?.delegate = context.coordinator

        context.coordinator.rootController = rootVC
        context.coordinator.nav = nav

        if !path.isEmpty {
            context.coordinator.isSyncing = true
            let initial = path.map { ChatHostingController(route: $0, rootView: destination($0)) }
            nav.setViewControllers([rootVC] + initial, animated: false)
            nav.setNavigationBarHidden(false, animated: false)
            context.coordinator.isSyncing = false
        } else {
            nav.setNavigationBarHidden(true, animated: false)
        }
        return nav
    }

    func updateUIViewController(_ nav: UINavigationController, context: Context) {
        context.coordinator.isUpdatingFromSwiftUI = true
        defer { context.coordinator.isUpdatingFromSwiftUI = false }
        context.coordinator.parent = self
        // Avoid re-evaluating the covered root TabView hierarchy while a pushed chat is active on top;
        // refresh immediately whenever the root TabView is actually visible (including while a pop
        // transition finishes clearing `path`).
        if nav.viewControllers.count <= 1 {
            context.coordinator.rootNeedsRefresh = false
            context.coordinator.rootController?.rootView = root
        } else {
            context.coordinator.rootNeedsRefresh = true
        }
        context.coordinator.syncStack(in: nav)
    }

    final class ChatHostingController: UIHostingController<Destination> {
        let route: CompactChatRoute

        init(route: CompactChatRoute, rootView: Destination) {
            self.route = route
            super.init(rootView: rootView)
            navigationItem.largeTitleDisplayMode = .never
            navigationItem.backButtonDisplayMode = .minimal
        }

        @available(*, unavailable)
        required init?(coder aDecoder: NSCoder) { fatalError("not used from a nib") }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = UIColor(named: "Background") ?? .systemBackground
        }
    }

    @MainActor
    final class Coordinator: NSObject, UINavigationControllerDelegate, UIGestureRecognizerDelegate {
        var parent: CompactChatHost
        weak var nav: UINavigationController?
        var rootController: UIHostingController<Root>?
        var rootNeedsRefresh = false
        var isSyncing = false
        var isUpdatingFromSwiftUI = false
        private var pendingSync = false
        /// Last `parent.path` value already consumed from SwiftUI. Prevents a SwiftUI re-render
        /// (e.g. tapping 探索 right after returning from a Bot chat) from re-pushing a route that
        /// UIKit already popped before `path` finished clearing back to `[]`.
        private var lastSyncedPath: [CompactChatRoute]

        init(parent: CompactChatHost) {
            self.parent = parent
            self.lastSyncedPath = parent.path
        }

        private func currentRoutes(in nav: UINavigationController) -> [CompactChatRoute] {
            nav.viewControllers.dropFirst().compactMap { ($0 as? ChatHostingController)?.route }
        }

        func syncStack(in nav: UINavigationController) {
            guard let rootController else { return }
            let desired = parent.path
            guard desired != lastSyncedPath else { return }
            if let coordinator = nav.transitionCoordinator {
                if !pendingSync {
                    pendingSync = true
                    coordinator.animate(alongsideTransition: nil) { [weak self, weak nav] _ in
                        guard let self, let nav, self.pendingSync else { return }
                        self.pendingSync = false
                        self.syncStack(in: nav)
                    }
                }
                return
            }

            lastSyncedPath = desired
            let current = currentRoutes(in: nav)
            guard desired != current else { return }

            isSyncing = true
            defer { isSyncing = false }

            if desired.count == current.count + 1, Array(desired.dropLast()) == current, let next = desired.last {
                let vc = ChatHostingController(route: next, rootView: parent.destination(next))
                nav.pushViewController(vc, animated: true)
                return
            }

            if desired.isEmpty {
                nav.popToRootViewController(animated: true)
                return
            }

            if desired.count < current.count, Array(current.prefix(desired.count)) == desired {
                nav.popToViewController(nav.viewControllers[desired.count], animated: true)
                return
            }

            var existing: [CompactChatRoute: ChatHostingController] = [:]
            for case let vc as ChatHostingController in nav.viewControllers.dropFirst() {
                existing[vc.route] = vc
            }
            let targetVCs = desired.map { route in
                existing[route] ?? ChatHostingController(route: route, rootView: parent.destination(route))
            }
            let sameTop = desired.last == current.last
            nav.setViewControllers([rootController] + targetVCs, animated: !sameTop)
        }

        private func commitUIKitPopIfNeeded(in nav: UINavigationController) {
            guard !isSyncing else { return }
            let actual = currentRoutes(in: nav)
            // If SwiftUI already asked for a brand-new route while the pop was in flight,
            // don't overwrite `parent.path`; just advance `lastSyncedPath` so `pendingSync` pushes it.
            guard !pendingSync, parent.path == lastSyncedPath else {
                lastSyncedPath = actual
                return
            }
            guard actual != parent.path else {
                lastSyncedPath = actual
                return
            }
            if isUpdatingFromSwiftUI {
                DispatchQueue.main.async { [weak self, weak nav] in
                    guard let self, let nav, !self.isSyncing, !self.pendingSync,
                          self.parent.path == self.lastSyncedPath else { return }
                    let latest = self.currentRoutes(in: nav)
                    self.lastSyncedPath = latest
                    if self.parent.path != latest { self.parent.path = latest }
                }
            } else {
                lastSyncedPath = actual
                parent.path = actual
            }
        }

        func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
            let isRoot = viewController === rootController
            if isRoot && rootNeedsRefresh {
                rootNeedsRefresh = false
                rootController?.rootView = parent.root
            }
            navigationController.setNavigationBarHidden(isRoot, animated: animated)
            if let tc = navigationController.transitionCoordinator {
                tc.animate(alongsideTransition: nil) { [weak self, weak navigationController] ctx in
                    guard let self, let nav = navigationController, !ctx.isCancelled else { return }
                    self.commitUIKitPopIfNeeded(in: nav)
                }
            }
        }

        func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
            let isRoot = viewController === rootController
            if navigationController.isNavigationBarHidden != isRoot {
                navigationController.setNavigationBarHidden(isRoot, animated: false)
            }
            commitUIKitPopIfNeeded(in: navigationController)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav, gestureRecognizer === nav.interactivePopGestureRecognizer else { return true }
            return nav.viewControllers.count > 1 && nav.transitionCoordinator == nil
        }
    }
}

/// iOS 18 on an iPhone: the tab bar takes a new appearance (深色 → 浅色) but its buttons and its
/// background keep the old one. The unselected icons were drawn in dark mode's grey over a light
/// page, almost invisible, the badges in dark mode's red, and the bar's background, where a list
/// ran under it (探索), dark; switching tabs did not bring it back, only a new launch. The bar
/// itself has the new appearance, nothing overrides its subviews' (seen in the debugger): UIKit
/// does not pass the change on to them. Changing the bar's own once more does, so after each
/// change, where they still differ, it is set to the other appearance and back, at once, which
/// draws nothing in between. iOS 26 and the iPad are not affected; iOS 17 has no `Tab`.
private struct TabBarAppearanceFollower: UIViewRepresentable {
    func makeUIView(context: Context) -> Follower { Follower() }
    func updateUIView(_ view: Follower, context: Context) {}

    final class Follower: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            guard #unavailable(iOS 26.0), UIDevice.current.userInterfaceIdiom == .phone else { return }
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: Follower, _: UITraitCollection) in
                // After UIKit and SwiftUI are done with the change, and once more a moment later
                // for a bar SwiftUI updates after that.
                DispatchQueue.main.async { view.refresh() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { view.refresh() }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        /// The tab bar of this window: the tab view's controller is beside this view, not above it.
        private var bar: UITabBar? {
            var pending = [window?.rootViewController].compactMap { $0 }
            while let next = pending.popLast() {
                if let tabs = next as? UITabBarController { return tabs.tabBar }
                pending.append(contentsOf: next.children)
            }
            return nil
        }

        private func refresh() {
            guard let bar, bar.overrideUserInterfaceStyle == .unspecified else { return }
            let style = bar.traitCollection.userInterfaceStyle
            guard bar.subviews.contains(where: { $0.traitCollection.userInterfaceStyle != style }) else { return }
            bar.overrideUserInterfaceStyle = style == .dark ? .light : .dark
            bar.layoutIfNeeded()
            bar.overrideUserInterfaceStyle = .unspecified
            bar.layoutIfNeeded()
        }
    }
}

/// The tab bar's sidebar (an iPad) fills the row the keyboard focus is on with the accent colour,
/// as a hardware keyboard or a trackpad brings about, and draws on it in colours meant for a mid
/// colour like the system's blue. The accent is the ink, near white or near black: iPadOS 27 draws
/// the selected row's title, icon and count white, a white capsule with nothing to read in dark mode;
/// iPadOS 26 draws a row the focus passes over in the label colour, black on black in light mode,
/// white on white in dark mode. Where the sidebar fills a row with the ink, it is a mid grey instead
/// (the same in both appearances, which white and black both read on); the rest is the system's.
/// SwiftUI has no say in the sidebar's rows, so this stands in for its delegate, passes it
/// everything, and only sets the fill.
///
/// The sidebar does not ask its delegate again when a row's state changes (selected, focused):
/// it applies the configuration it last got to the new state. So what is set is the same in every
/// state, and only turns the ink into grey; colours set for the state at hand stayed on the row
/// after it moved on (the title of a row no longer selected went dark on the dark sidebar).
///
/// The simulator gives the sidebar no focus. Check it on an iPad with a keyboard, in both
/// appearances: open the sidebar, select a row, press the arrow keys.
@available(iOS 18.0, *)
private struct SidebarFocusFill: UIViewRepresentable {
    func makeUIView(context: Context) -> Installer { Installer() }
    func updateUIView(_ view: Installer, context: Context) { view.install() }

    final class Installer: UIView {
        private let rows = Rows()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // The tab view's controller is set up after this view is in the window.
            DispatchQueue.main.async { [weak self] in self?.install() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            install()
        }

        /// In front of SwiftUI's delegate, again if SwiftUI has set its own since. The rows the
        /// sidebar has already made are made again, through it.
        func install() {
            guard let tabs = controller, let current = tabs.sidebar.delegate, current !== rows else { return }
            rows.inner = current
            tabs.sidebar.delegate = rows
            for tab in tabs.tabs { tabs.sidebar.reconfigureItem(for: tab) }
        }

        /// The tab bar controller of this window: the tab view's controller is beside this view.
        private var controller: UITabBarController? {
            var pending = [window?.rootViewController].compactMap { $0 }
            while let next = pending.popLast() {
                if let tabs = next as? UITabBarController { return tabs }
                pending.append(contentsOf: next.children)
            }
            return nil
        }
    }

    /// The sidebar's delegate: SwiftUI's, with the rows' fill added.
    final class Rows: NSObject, UITabBarController.Sidebar.Delegate {
        /// SwiftUI's delegate. Everything this one does not answer goes to it.
        weak var inner: UITabBarController.Sidebar.Delegate?

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || inner?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            inner?.responds(to: selector) == true ? inner : super.forwardingTarget(for: selector)
        }

        /// A row the sidebar makes. Asked again only when a tab changes (`update`), not when the
        /// row's state does, so the fill goes in here as well.
        func tabBarController(_ tabBarController: UITabBarController, sidebar: UITabBarController.Sidebar, itemFor request: UITabSidebarItem.Request) -> UITabSidebarItem {
            let item = inner?.tabBarController?(tabBarController, sidebar: sidebar, itemFor: request) ?? UITabSidebarItem(request: request)
            Self.fillGrey(item)
            return item
        }

        func tabBarController(_ tabBarController: UITabBarController, sidebar: UITabBarController.Sidebar, update item: UITabSidebarItem) {
            inner?.tabBarController?(tabBarController, sidebar: sidebar, update: item)
            Self.fillGrey(item)
        }

        private static func fillGrey(_ item: UITabSidebarItem) {
            var background = item.backgroundConfiguration
            background.backgroundColorTransformer = fill
            item.backgroundConfiguration = background
        }

        /// The ink, as the sidebar fills a row with it, made grey; any other colour as it is. The
        /// sidebar hands over its tint already resolved, so the ink is told apart by its value.
        private static let fill = UIConfigurationColorTransformer { color in
            UIColor { traits in
                let resolved = color.resolvedColor(with: traits)
                return inks.contains { same(resolved, $0) } ? grey : resolved
            }
        }

        private static let inks = [UIUserInterfaceStyle.light, .dark].compactMap {
            UIColor(named: "AccentColor")?.resolvedColor(with: UITraitCollection(userInterfaceStyle: $0))
        }

        /// #767676: white reads on it at 4.54:1 and black at 4.62:1, both past the 4.5 that text needs.
        private static let grey = UIColor(red: 0x76 / 255.0, green: 0x76 / 255.0, blue: 0x76 / 255.0, alpha: 1)

        private static func same(_ color: UIColor, _ other: UIColor) -> Bool {
            var a: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            var b = a
            guard color.getRed(&a.0, green: &a.1, blue: &a.2, alpha: &a.3),
                  other.getRed(&b.0, green: &b.1, blue: &b.2, alpha: &b.3) else { return false }
            let near = { (x: CGFloat, y: CGFloat) in abs(x - y) < 0.5 / 255 }
            return near(a.0, b.0) && near(a.1, b.1) && near(a.2, b.2) && near(a.3, b.3)
        }
    }
}

/// The detail column of the split view (an iPad before iOS 18) in the window in front.
@MainActor
private enum SplitDetail {
    /// Back to the column's first page, unanimated. SwiftUI follows it as it follows the back button.
    static func popToRoot() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var pending = [(windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController].compactMap { $0 }
        while let next = pending.popLast() {
            guard let split = next as? UISplitViewController else {
                pending.append(contentsOf: next.children)
                continue
            }
            let detail = split.viewController(for: .secondary)
            guard let stack = (detail as? UINavigationController) ?? detail?.navigationController, stack.viewControllers.count > 1 else { return }
            stack.popToRootViewController(animated: false)
            // Carried out now: left for the next layout, the pages are still there when SwiftUI
            // next sets the column's, and they stay.
            stack.view.layoutIfNeeded()
            return
        }
    }
}

/// On the sidebar column: the system's sidebar button, kept or removed (`systemSidebarButton`).
private struct SidebarToggle: ViewModifier {
    let system: Bool

    func body(content: Content) -> some View {
        if system { content } else { content.toolbar(removing: .sidebarToggle) }
    }
}

/// iPadOS 18 floats the tab bar at the top of the window, over the bars below it. A bar the
/// width of the window keeps its items clear of it (it grows, and its title goes to a second row);
/// the bars of a split view's columns do not: the conversation's title, centred in its column, sat
/// under the tab bar (a new conversation's model picker could not be read or tapped), and so did
/// the buttons near it. While the tab bar is there, the 会话 and Bot tabs' split views start under it.
/// From iOS 26 the system does this itself, but loses it when the sidebar folds back into the tab
/// bar; on iOS 27 it also has two ways of doing it and has to be kept to one (`SplitBelowTabBar`).
/// A phone's tab bar is at the bottom.
private struct BelowFloatingTabBar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), UIDevice.current.userInterfaceIdiom == .pad {
            content.background(SplitBelowTabBar())
        } else {
            content
        }
    }
}

/// The split view's bars are UIKit's, laid out from its safe area: what SwiftUI insets or pads
/// inside a column does not move them. So before iOS 26 the split view controller's own safe area
/// is pushed down by one bar, and back up once the tab bar is away (turned into the sidebar, or
/// hidden). It is in both columns: the sidebar can take the tab bar's place without the
/// conversation's column changing size, and then the list is what goes or comes back.
///
/// iOS 27 keeps the bars clear by itself, but not the same way each time (seen on iPadOS 27.2;
/// 26.4 does not do this). A tab shown for the first time has the tab bar's height in its page's
/// safe area, and the split view starts below the bar. Shown again, the page's safe area is the
/// window's, the split view starts under the tab bar, and its columns' bars are moved down
/// instead. The first turns into the second piecemeal: the split view moves its bars down as soon
/// as its own layout changes (the list hidden, a sheet with the keyboard up) while the page still
/// keeps it below the tab bar, and both title rows stand a row too low until the tab is left and
/// come back to. So a page found the first way is made to work its safe area out again, which
/// takes it to the second at once, where it stays.
///
/// The second way is lost when the sidebar folds back into the tab bar (upright, where it lies
/// over the page; seen on iPadOS 27.2, and 26.4 ends up the same): the columns' bars are not
/// moved down again and stay under the tab bar until the list is hidden and shown. A tab picked
/// in that sidebar and shown for the first time comes up the same. A column found there has its
/// page work its safe area out again too, which moves the bars back down.
///
/// iPadOS 26 floats the list's column as a panel that starts below the tab bar, and gives it the
/// tab bar's height in its safe area as well: the list's title stood a row below the
/// conversation's. That room is taken off the column again (`unpad`).
@available(iOS 18.0, *)
private struct SplitBelowTabBar: UIViewRepresentable {
    func makeUIView(context: Context) -> Adjuster { Adjuster() }
    func updateUIView(_ view: Adjuster, context: Context) { view.setNeedsLayout() }

    final class Adjuster: UIView {
        /// The page was asked once since this view came into the window: asked again while the
        /// answer stays the same, laying out would never end.
        private var settled = false
        /// The page is about to be asked for a column under the tab bar, and the times in a row
        /// it was asked to no effect: it is not asked for ever.
        private var asking = false
        private var asked = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            settled = false
            asked = 0
            adjust()
            // Shown or hidden with the sidebar: what it says is settled once that has happened.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.adjust() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            adjust()
        }

        /// Before iOS 26 the sidebar lies over an upright page, and nothing here is laid out as it
        /// opens or folds back; a trait does change with it (not a public one). Without this the
        /// room for the tab bar was taken away by a layout that came while the sidebar was open
        /// (the app going to the background makes one) and not given back when the tab bar
        /// returned. Not at once: sideways the list's column goes and comes back with the
        /// sidebar, which lays this out anyway, and room made before that leaves the list's
        /// buttons a few points off.
        override func traitCollectionDidChange(_ previous: UITraitCollection?) {
            super.traitCollectionDidChange(previous)
            if #available(iOS 26.0, *) { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.adjust() }
        }

        private func adjust() {
            var split: UISplitViewController?
            var tabs: UITabBarController?
            var responder: UIResponder? = self
            while let next = responder {
                if split == nil, let found = next as? UISplitViewController { split = found }
                if let found = next as? UITabBarController { tabs = found; break }
                responder = next.next
            }
            guard let split, let tabs else { return }
            if #available(iOS 26.0, *) {
                var page: UIViewController = split
                while let parent = page.parent, parent !== tabs { page = parent }
                guard page.parent === tabs else { return }
                if #available(iOS 27.0, *) { settle(page, in: tabs) }
                unpad(split)
                uncover(split, on: page, in: tabs)
                return
            }
            let floating = !tabs.isTabBarHidden && tabs.sidebar.isHidden
                && tabs.traitCollection.horizontalSizeClass == .regular
            let top: CGFloat = floating ? 50 : 0
            if split.additionalSafeAreaInsets.top != top { split.additionalSafeAreaInsets.top = top }
        }

        /// The tab's page, when its safe area still holds the tab bar's height, works it out again.
        private func settle(_ page: UIViewController, in tabs: UITabBarController) {
            guard !settled, page.view.safeAreaInsets.top > tabs.view.safeAreaInsets.top else { return }
            settled = true
            ask(page)
        }

        /// This view's column, found under the tab bar, has the page work its safe area out again.
        /// Not at once: asked while the sidebar is still folding, the page answers the same, and
        /// often the first time after that too. So it is asked a moment later, and again while the
        /// column is still there.
        private func uncover(_ split: UISplitViewController, on page: UIViewController, in tabs: UITabBarController) {
            guard !asking, asked < 20, covered(split, on: page, in: tabs) else { return }
            asking = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                // `asking` is still set: the layout this starts does not ask for another.
                if self.covered(split, on: page, in: tabs) { self.ask(page) }
                self.asking = false
                self.asked = self.covered(split, on: page, in: tabs) ? self.asked + 1 : 0
                self.uncover(split, on: page, in: tabs)
            }
        }

        /// The tab bar floats over this view's column: its height is neither in the page's safe
        /// area nor in the column's own, and the column does not start below the bar anyway.
        private func covered(_ split: UISplitViewController, on page: UIViewController, in tabs: UITabBarController) -> Bool {
            guard window != nil, !tabs.isTabBarHidden, tabs.sidebar.isHidden, tabs.traitCollection.horizontalSizeClass == .regular,
                  page.view.safeAreaInsets.top <= tabs.view.safeAreaInsets.top,
                  let column = split.children.first(where: { isDescendant(of: $0.view) }), !clear(column, in: split) else { return false }
            return column.view.safeAreaInsets.top <= split.view.safeAreaInsets.top
        }

        /// iPadOS 26 floats the list's column as a panel that starts below the tab bar, and still
        /// gives it the tab bar's height in its safe area: the list's title stood a row below the
        /// conversation's, under an empty band (seen on iPadOS 26.5, upright and sideways; iPadOS
        /// 27's list is not a panel and starts under the tab bar like the conversation). A column
        /// that starts where the other columns' bars start, or below, needs no room at its top, so
        /// what it was given is taken away; and given back once the column starts above that again.
        private func unpad(_ split: UISplitViewController) {
            guard window != nil, let column = split.children.first(where: { isDescendant(of: $0.view) }) else { return }
            let inset = column.additionalSafeAreaInsets.top
            if clear(column, in: split) {
                let room = column.view.safeAreaInsets.top
                if room > 0 { column.additionalSafeAreaInsets.top = inset - room }
            } else if inset < 0 {
                column.additionalSafeAreaInsets.top = 0
            }
        }

        /// The column starts no higher than where another column's bars were moved down to, below
        /// the tab bar: it is clear of the tab bar already. Only a column whose bars were moved down
        /// tells where that is (one whose bars are under the tab bar, or that starts below it, does
        /// not), so with none such, or alone in the split view, the column is not clear.
        private func clear(_ column: UIViewController, in split: UISplitViewController) -> Bool {
            let floor = split.view.safeAreaInsets.top
            let bars = split.children
                .filter { $0 !== column && $0.viewIfLoaded?.window != nil && $0.view.safeAreaInsets.top > floor }
                .map { $0.view.convert(CGPoint.zero, to: nil).y + $0.view.safeAreaInsets.top }
                .min()
            guard let bars else { return false }
            return column.view.convert(CGPoint.zero, to: nil).y >= bars - 0.5
        }

        /// A safe area changed and put back is what makes a page work its own out again.
        private func ask(_ page: UIViewController) {
            page.additionalSafeAreaInsets.top += 1
            page.view.layoutIfNeeded()
            page.additionalSafeAreaInsets.top -= 1
            page.view.layoutIfNeeded()
        }
    }
}

extension BotRoute {
    /// `path` as a `NavigationPath` (`MainView.botStackInSplit`).
    fileprivate static func erased(_ path: Binding<[BotRoute]>) -> Binding<NavigationPath> {
        Binding(get: { NavigationPath(path.wrappedValue) }, set: { next in
            let pages = path.wrappedValue
            if next.count <= pages.count {
                path.wrappedValue = Array(pages.prefix(next.count))
            } else if let pushed = routes(in: next) {
                path.wrappedValue = pushed
            }
        })
    }

    /// What a row of the list pushed is read from the path's own encoding, the only way it gives
    /// its pages back: the type's name and the page as JSON for each, the last one first.
    private static func routes(in path: NavigationPath) -> [BotRoute]? {
        guard let codable = path.codable, let data = try? JSONEncoder().encode(codable),
              let fields = try? JSONDecoder().decode([String].self, from: data) else { return nil }
        var routes: [BotRoute] = []
        for index in stride(from: 1, to: fields.count, by: 2) {
            guard let route = try? JSONDecoder().decode(BotRoute.self, from: Data(fields[index].utf8)) else { return nil }
            routes.insert(route, at: 0)
        }
        return routes
    }
}

/// The path of a navigation stack in a split view's detail, handed over once the stack is on
/// screen. Before iOS 18 a stack that first shows there with pages already on its path never
/// finishes that update: the main thread turns inside SwiftUI for good. The app froze as it
/// launched back onto a Bot's chat (and at every launch after), and when a Bot's chat was opened
/// from a conversation (a toast, something shared to a Bot); a window grown wide with a chat
/// open, or a big iPhone turned sideways with one pushed over another, makes a stack the same
/// way. So the stack shows with nothing pushed and takes its pages a moment later, unanimated:
/// they are there as they would have been. From iOS 18 the path is passed as it is.
private struct DetailPath<Route: Hashable, Content: View>: View {
    @Binding var path: [Route]
    @ViewBuilder let content: (Binding<[Route]>) -> Content
    @State private var shown = false

    var body: some View {
        if #available(iOS 18.0, *) {
            content($path)
        } else {
            // Nothing is written back before then: the pages waiting on `path` are not lost.
            content(Binding(get: { shown ? path : [] }, set: { if shown { path = $0 } }))
                .task {
                    var quiet = Transaction()
                    quiet.disablesAnimations = true
                    withTransaction(quiet) { shown = true }
                }
        }
    }
}

/// A split view's list as the workbench beside the conversation borrows its room (`WorkbenchRoom`).
private struct LentList {
    /// Put away for the workbench, not by the user: it comes back once the workbench no longer
    /// needs the room (`MainView.giveRoomBack`).
    var lent = false
    /// Being brought back by the app just now: not the user bringing it back (`MainView.listMoved`).
    var returning = false
    /// The times the user brought it back where the workbench needed its room (`SplitSidebar.listBack`).
    var back = 0
    /// The times the system brought it back as the window was resized (`SplitSidebar.resized`).
    var resized = 0
}

/// What each split view has for the workbench beside its conversation (`WorkbenchRoom`).
private struct SplitRooms: Equatable {
    var sessions = WorkbenchRoom()
    var bots = WorkbenchRoom()
    /// The split view of an iPad before iOS 18.
    var sidebar = WorkbenchRoom()
}

/// On a split view's list: its width as it is on screen (`WorkbenchRoom.list`). Out of sight it is
/// not measured again, so a width outside the column's own (280 to 360,
/// `navigationSplitViewColumnWidth`) is one in passing and not taken: as the split view is built
/// the list passes through a narrower one, and on iPadOS 18 through the whole split view's width,
/// which then stayed once the list made way, as if the list took all the room.
///
/// Inside `navigationSplitViewColumnWidth`, never outside: put around it, it kept the widths from
/// the split view, which then chose its own (on an iPhone Duo half open, the list out to the fold).
private struct ListWidth: ViewModifier {
    let measured: (CGFloat) -> Void

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if (280...360).contains($0) { measured($0) } }
    }
}

/// iPhone Duo held partly open like a book, the sidebar on the near page: the column beside
/// it starts on the far page, so nothing in it is read across the fold. A column the fold
/// cuts down the middle (the sidebar is away) stays whole: half a display would be left empty.
private struct PastTheFold: ViewModifier {
    @State private var inset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .padding(.leading, inset)
            // The width the column gives, whatever the content asks for: measured on content that
            // grows with the inset, the fold moves with it and the inset never settles (a group
            // chat with history, half open).
            .frame(minWidth: 0, maxWidth: .infinity)
            .background(Palette.background)
            .onGeometryChange(for: CGFloat.self) { proxy in
                guard let fold = proxy.fold, fold.height > fold.width, fold.midX < proxy.size.width / 2 else { return 0 }
                return max(0, fold.maxX)
            } action: { LayoutLoopGuard.tick("PastTheFold.inset"); inset = $0 }
    }
}

/// A navigation stack with a close button, for a list presented on its own.
struct SheetStack<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack { content.closeButton(dismiss) }
    }
}

/// A leftward swipe over the open drawer, reported as it follows the finger. It begins only for
/// a swipe that sets off sideways, to the left, from a point `accepts`: a scroll of the session
/// list never starts it, so nothing here runs while the list scrolls. On the root view, as
/// `DrawerEdgePan` is: pages presented above keep their own gestures.
private struct DrawerClosePan: UIViewRepresentable {
    let enabled: Bool
    /// Whether a swipe that started here (in the window) may close the drawer.
    let accepts: (CGPoint) -> Bool
    let changed: (CGFloat) -> Void
    /// Where the swipe would come to rest; 0 when it was cancelled.
    let ended: (CGFloat) -> Void

    func makeUIView(context: Context) -> Catcher { Catcher() }

    func updateUIView(_ view: Catcher, context: Context) {
        view.enabled = enabled
        view.accepts = accepts
        view.changed = changed
        view.ended = ended
    }

    final class Catcher: UIView, UIGestureRecognizerDelegate {
        var enabled = false
        var accepts: (CGPoint) -> Bool = { _ in true }
        var changed: (CGFloat) -> Void = { _ in }
        var ended: (CGFloat) -> Void = { _ in }
        private lazy var recognizer: UIPanGestureRecognizer = {
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(panned))
            recognizer.maximumNumberOfTouches = 1
            recognizer.delegate = self
            return recognizer
        }()

        override func didMoveToWindow() {
            recognizer.view?.removeGestureRecognizer(recognizer)
            window?.rootViewController?.view.addGestureRecognizer(recognizer)
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard enabled, let view = recognizer.view else { return false }
            let velocity = recognizer.velocity(in: view)
            guard velocity.x < 0, abs(velocity.x) > abs(velocity.y) else { return false }
            let now = recognizer.location(in: view), moved = recognizer.translation(in: view)
            return accepts(CGPoint(x: now.x - moved.x, y: now.y - moved.y))
        }

        /// The list under the finger keeps its own pan; everything else gives way once this one begins.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other.view is UIScrollView
        }

        @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
            let translation = recognizer.translation(in: recognizer.view).x
            switch recognizer.state {
            case .began, .changed: changed(translation)
            case .ended: ended(translation + recognizer.velocity(in: recognizer.view).x * 0.2)
            default: ended(0)
            }
        }
    }
}

/// A swipe from the screen's left edge, reported as it follows the finger. On the root view:
/// sheets above it keep their own edges.
private struct DrawerEdgePan: UIViewRepresentable {
    let enabled: Bool
    let changed: (CGFloat) -> Void
    /// Where the swipe would come to rest; 0 when it was cancelled.
    let ended: (CGFloat) -> Void

    func makeUIView(context: Context) -> Catcher { Catcher() }

    func updateUIView(_ view: Catcher, context: Context) {
        view.enabled = enabled
        view.changed = changed
        view.ended = ended
    }

    final class Catcher: UIView, UIGestureRecognizerDelegate {
        var enabled = true
        var changed: (CGFloat) -> Void = { _ in }
        var ended: (CGFloat) -> Void = { _ in }
        private lazy var recognizer: UIScreenEdgePanGestureRecognizer = {
            let recognizer = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(panned))
            recognizer.edges = .left
            recognizer.delegate = self
            return recognizer
        }()

        override func didMoveToWindow() {
            recognizer.view?.removeGestureRecognizer(recognizer)
            window?.rootViewController?.view.addGestureRecognizer(recognizer)
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool { enabled }

        @objc private func panned(_ recognizer: UIScreenEdgePanGestureRecognizer) {
            let translation = recognizer.translation(in: recognizer.view).x
            switch recognizer.state {
            case .began, .changed: changed(translation)
            case .ended: ended(translation + recognizer.velocity(in: recognizer.view).x * 0.2)
            default: ended(0)
            }
        }
    }
}

/// The numbers on the tab bar's 会话 and Bot tabs.
struct HomeBadges: Equatable {
    var waiting = 0
    var botPending = 0
}

/// Counts the tab bar's badges and hands `MainView` the numbers, which change far less often than
/// what they are counted from.
private struct HomeBadgeCounter: View {
    @Environment(AppModel.self) private var app
    @Binding var badges: HomeBadges

    var body: some View {
        Color.clear.onChange(of: HomeBadges(waiting: waitingCount, botPending: botPendingCount), initial: true) { _, counts in
            badges = counts
        }
    }

    /// What the 会话 tab's list shows waiting on the user: this phone's conversations and those on
    /// the computers. The Bots' and the groups' sessions are left out, as the list leaves them out:
    /// they count on the Bot tab.
    private var waitingCount: Int {
        let team = app.botTeam
        let teamSessions = team.teamSessionIds
        let local = app.sessions.keys.filter { id in
            app.isWaiting(id) && !app.isArchived(id) && !teamSessions.contains(id)
                && (team.teamWorkspaceId == nil || app.workspace(of: id)?.id != team.teamWorkspaceId)
        }
        let remote = app.remote.signedIn ? app.remote.listed().filter { $0.deviceOnline && $0.waiting }.count : 0
        return local.count + remote
    }

    /// What the Bots wait on the user for, on the Bot tab: each Bot's, and each group that stopped
    /// for the user (work handed within it paused, or members going back and forth without end).
    private var botPendingCount: Int {
        let team = app.botTeam
        return team.bots.reduce(0) { $0 + team.pendingCount(of: $1) } + team.rooms.filter(team.roomPaused).count
    }
}
