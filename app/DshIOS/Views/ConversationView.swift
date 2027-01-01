import SwiftUI

/// One conversation: its title and session menu in the top bar, the workbench on
/// the right, the timeline, and the composer. A blank session shows the
/// new-conversation state (model picker on top, headline, workspace chip,
/// suggestions, the large composer).
struct ConversationView: View {
    let sessionId: String
    @Binding var selection: String?
    /// Opens the drawer; nil where the sidebar is always shown (iPad).
    var openDrawer: (() -> Void)?
    /// Start a new conversation in another workspace (the workspace chip).
    var switchWorkspace: (Workspace) -> Void = { _ in }
    /// A Bot's chat or a group chat: its own title in the bar and its cards above the composer.
    var bot: BotChrome?
    @Environment(\.botTimeline) private var botTimeline
    @Environment(\.botComposer) private var botComposer
    /// The global automation page (the reminders sheet leads there).
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    /// The split view's sidebar, as far as the conversation reaches it: room for the workbench, and
    /// (in a Bot's chat, which is pushed and has no drawer button of its own) the sidebar's button.
    @Environment(\.splitSidebar) private var splitSidebar
    @Environment(\.workbenchInSheet) private var workbenchInSheet
    @Environment(\.openWorkbenches) private var openWorkbenches
    @State private var model: SessionModel?
    /// `model` is held in `app.localSessions` while the page is on screen: taken as it appears, given back as it goes.
    @State private var held = false
    @State private var context = ComposerContext()
    @State private var workbenchOpen = false
    /// On screen: not under a page pushed over it, nor on a tab out of sight (`shareRoom`).
    @State private var inFront = false
    /// The workbench's tab, kept as the last one looked at in any conversation (`WorkbenchTab.last`).
    /// A state of this view and not an `@AppStorage`: the binding of one is a new one on every
    /// pass of this body, so the workbench beside the conversation was set again each time
    /// (`WorkbenchBeside`), and what it shows was worked out again at every write to the
    /// defaults, whichever key.
    @State private var workbenchTab = WorkbenchTab.last
    /// The browser opened full screen from the chat.
    @State private var fullBrowser: BrowserModel?
    /// Interactions swiped away; they stay answerable from the 「等你允许」 line.
    @State private var deferred: Set<String> = []
    @State private var showNewWorkspace = false
    @State private var showDeepSeekImport = false
    @State private var jobs = JobsModel()
    @State private var headerSheet: SessionHeaderSheet?
    /// 「分享为图片」, from the title's menu (every round) or a reply's (its round).
    @State private var sharing: ShareFocus?
    private var presets: AgentPresetCatalog { app.agentPresets }
    /// Isolated scroll state: crossing the bottom threshold updates only the floating
    /// scroll buttons, never redrawing `ConversationView` or its timeline.
    @State private var scrollState = TimelineScrollState()
    @State private var showTurns = false
    @State private var timelineTop: CGFloat = 0
    @State private var timelineSize: CGSize = .zero
    /// What a timeline row opened. Up here, not on the row: a turn that closes folds its rows
    /// and would take the sheet along, and an approval arriving must be able to take over.
    @State private var detail: TimelineDetail?
    @State private var actionsBox = ConversationActions.Box()
    @State private var scrollBox = TimelineScroll.Box()
    @State private var workbenchCommandsBox = WorkbenchCommands.Box()
    /// Approvals seen since none were waiting, for the 「1/3」 of the sheet.
    @State private var approvalBatch: Set<String> = []
    @State private var keyboardUp = false
    @State private var composerFocused = false
    /// The new-conversation page's free height: a short one drops the headline.
    @State private var heroHeight: CGFloat = .infinity
    /// iPhone Duo held partly open like a laptop: where the fold crosses that page.
    @State private var heroFold: CGFloat?
    /// A status or composer sheet is up: approvals and questions present once it has gone
    /// (a second sheet can't stack on it, and one that failed to show would be lost).
    @State private var inputSheetUp = false
    #if DEBUG
    @State private var demoApproval: PendingApproval?
    @State private var demoQuestion: PendingQuestion?
    private var questionForChecks: PendingQuestion {
        PendingQuestion(QuestionRequest(eventId: "demo", request: [
            "questions": [[
                "id": "q", "header": "抖音需要登录",
                "question": "抖音网页版现在不给未登录用户看搜索结果（页面直接弹「登录后即可搜索更多精彩视频」，手机版还跳验证码）。搜索得先登录，这一步只能你来做。你想怎么办？",
                "options": [
                    ["label": "我来登录，你接着搜 (推荐)", "description": "在右边的浏览器里扫码或用验证码登录，登录好告诉我。"],
                    ["label": "改看精选页", "description": "精选页（/jingxuan）不登录也能看，但那是频道推荐流，不是搜索结果的第 2 页。"],
                    ["label": "换一个平台搜，比如 B 站或小红书", "description": "离开抖音，用不需要登录的站完成「搜索 + 第 2 页」这件事。"],
                ],
            ]],
        ]))
    }
    #if targetEnvironment(simulator)
    @State private var visualFixtureLoaded = false
    #endif
    #endif

    var body: some View {
        Group {
            if let model {
                content(model)
            } else {
                ConversationLoading().background(Palette.background)
            }
        }
        .task(id: app.revision("plugin-manager/changed")) {
            let needsPlugins = bot != nil || (botComposer == nil && app.botTeam.botOwning(sessionId) != nil)
            if needsPlugins { await app.plugins.refresh(revision: app.revision("plugin-manager/changed")) }
        }
        // Known to the list, it is taken up before the page is first drawn: 新会话 over a
        // conversation shows the new one in the same page, and it was blank for a moment.
        .onAppear { if !held, app.sessions[sessionId] != nil { hold() } }
        .task {
            if !held {
                // A child opens by its parent's address, which the list knows.
                if app.sessions[sessionId] == nil { await app.refreshSessions() }
                hold()
            }
            if model != nil { await context.load(app: app) }
        }
        .task(id: "\(sessionId)-\(app.generation)") { await jobs.follow(sessionId: sessionId, app: app) }
        .task(id: AgentPresetCatalog.revision(app)) { await app.agentPresets.load(app: app) }
        .onDisappear {
            guard held else { return }
            held = false
            app.localSessions.release(sessionId)
        }
        .trackKeyboard($keyboardUp)
        // A key saved, an account signed in or a provider's models changed change what the model
        // picker can offer (MS-03).
        .task(id: app.modelCatalogRevision) {
            if model != nil { await context.load(app: app) }
        }
        #if DEBUG
        .task {
            switch UserDefaults.standard.string(forKey: "dshOpen") {
            case "call":
                // A voice call on this conversation, as its button would start it (`DSH_CALL_AUDIO` feeds it).
                try? await Task.sleep(for: .seconds(2))
                let botId = botTimeline.flatMap { timeline in app.botTeam.bots.first { $0.sessionId == timeline.sessionId }?.id }
                CallCenter.shared.start(sessionId: sessionId, botId: botId, title: botId.flatMap { app.botTeam.bot($0)?.name } ?? app.title(of: sessionId), app: app)
            case "workbench": workbenchOpen = true
            case "filesearch":
                workbenchTab = .files
                workbenchOpen = true
            case "approval":
                // As for the question fixture, let the conversation finish presenting.
                try? await Task.sleep(for: .seconds(UserDefaults.standard.double(forKey: "dshDelay") + 1))
                guard !Task.isCancelled else { return }
                demoApproval = PendingApproval(id: "demo", toolName: "bash", callId: nil, reason: "允许本次操作使用 danger-full-access 权限：当前处于 workspace-write 模式，写不到工作区以外。这条命令会删除 build/ 下约 1.4 GB 的文件，再重新下载依赖，失败时不会自动恢复，需要手动重新构建一次才能继续。")
            case "question":
                // `-dshDelay <s>` leaves time to focus the composer first.
                try? await Task.sleep(for: .seconds(UserDefaults.standard.double(forKey: "dshDelay") + 1))
                demoQuestion = questionForChecks
            case "timeline":
                try? await Task.sleep(for: .seconds(2))
                model?.debugLoadFixture(TimelineFixture.events)
            case "historyscroll":
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await model?.debugLoadPagedHistory()
            default: break
            }
        }
        #if targetEnvironment(simulator)
        .task(id: held && inFront && selection == sessionId && model?.loaded == true && scenePhase == .active) {
            guard HistoryScrollProbe.run != nil, held, inFront, scenePhase == .active, selection == sessionId,
                  bot == nil, let model, model.sessionId == sessionId, model.loaded, !model.hasItems,
                  !model.running, model.composer.isEmpty, !Task.isCancelled else { return }
            await model.debugLoadPagedHistory(deferOlderPage: true)
        }
        .task(id: held && inFront && selection == sessionId && model?.loaded == true && scenePhase == .active) {
            guard TimelineFixture.visualRun != nil,
                  held, inFront, scenePhase == .active,
                  selection == sessionId, bot == nil, !visualFixtureLoaded,
                  let model, model.sessionId == sessionId, model.loaded, !model.hasItems,
                  !model.running, model.live.isEmpty, model.composer.isEmpty, !Task.isCancelled else { return }
            visualFixtureLoaded = true
            if TimelineFixture.studyLayoutRequested {
                model.debugLoadFixture(TimelineFixture.studyLayout)
            } else {
                demoQuestion = questionForChecks
            }
        }
        #endif
        .cardSheet(item: $demoApproval) { approval in
            ApprovalSheet(approval: approval, call: ToolCall(id: "demo", name: "bash", arguments: ["command": .string((1...30).map { "rm -rf build/cache-\($0)" }.joined(separator: " &&\n"))], rawArguments: ""), position: (1, 3)) { _ in demoApproval = nil }
        }
        .cardSheet(item: $demoQuestion) { question in
            if let model { QuestionSheet(model: model, question: question) }
        }
        #endif
    }

    private static let bottomId = "timeline-bottom"

    /// Kept from the last time it was open, it shows at once and catches up behind.
    private func hold() {
        let app = self.app, sessionId = self.sessionId
        let session = app.localSessions.acquire(sessionId) {
            let session = SessionModel(sessionId: sessionId, app: app)
            session.subagentAddress = app.subagentAddress(for: sessionId)
            return session
        }
        session.modelCatalog = context
        model = session
        held = true
    }

    private func voiceInFront(of model: SessionModel) -> Bool {
        guard held, inFront, self.model === model, model.sessionId == sessionId else { return false }
        guard bot == nil ? selection == sessionId : selection == nil || selection == sessionId else { return false }
        return headerSheet == nil && sharing == nil && detail == nil && fullBrowser == nil
            && !showTurns && !showDeepSeekImport && !showNewWorkspace
            && presentedInteractionId(model) == nil && (!workbenchOpen || workbenchBeside)
    }

    /// On the next pass, once the new rows have their heights.
    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true, explicit: Bool = false) {
        // A queued layout callback may outlive the user's decision to read earlier text.
        // Check both now and when the next pass actually executes.
        guard explicit || (scrollState.atBottom && scrollBox.canFollow) else { return }
        Task { @MainActor in
            guard explicit || (scrollState.atBottom && scrollBox.canFollow) else { return }
            if animated {
                withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(Self.bottomId, anchor: .bottom) }
            } else {
                proxy.scrollTo(Self.bottomId, anchor: .bottom)
            }
        }
    }

    private func isBlank(_ model: SessionModel) -> Bool {
        bot == nil && model.subagentAddress == nil && model.loaded && !model.hasItems && model.live.isEmpty && !model.running
            && model.composer.bubbles.isEmpty
    }

    @ViewBuilder
    private func timelineSurface(_ model: SessionModel, blank: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                TimelineRows {
                    TimelineList(model: model)
                        .modifier(LinkOpening())
                    TimelineFoot(sessionId: sessionId, roomId: roomId, showsJobs: hasTools, jobs: jobs, browserShown: browserBeside, chips: !blank && (hasTools || roomId != nil)).id(Self.bottomId)
                }
                .background(TimelineScrollAttachment(box: scrollBox, state: scrollState, follow: {
                    scrollToBottom(proxy, animated: false)
                }))
            }
            // Until the first read answers; a conversation known to be blank shows its own start.
            // The fade is the overlay's alone: animating the timeline's arrival would carry it past
            // the bottom anchor, and the page would open above the last message.
            .overlay {
                ZStack {
                    if !model.loaded && app.sessions[sessionId]?.blank != true {
                        ConversationLoading().transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.2), value: model.loaded)
            }
            // The first read in: open at the last message.
            .onChange(of: model.loaded) { _, loaded in
                if loaded { scrollState.atBottom = true; scrollToBottom(proxy, animated: false) }
            }
            #if DEBUG && targetEnvironment(simulator)
            // The history fixture seeds an already loaded blank model, so it does not
            // emit the first-read loaded transition above. Use the same initial scroll
            // action when its first real page becomes visible; do not disarm pagination.
            .onChange(of: HistoryScrollProbe.run == nil ? nil : model.items.first?.id) { old, first in
                if old == nil, first == "u211", model.items.count == 30 {
                    scrollState.atBottom = true
                    scrollToBottom(proxy, animated: false)
                }
            }
            #endif
            .environment(\.timelineScroll, TimelineScroll(scrollBox, top: timelineTop, height: timelineSize.height))
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { timelineTop = $0 }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { timelineSize = $0 }
            .modifier(TimelineAnchor())
            .modifier(TimelineBottomFollow(scrollState: scrollState, box: scrollBox) { scrollToBottom(proxy, animated: $0) })
            // Any drag on the timeline hides the keyboard (`.interactively` only does when the finger reaches it),
            // even when the timeline is too short to scroll; so does a tap outside the composer.
            .scrollDismissesKeyboard(.immediately)
            .scrollBounceBehavior(.always)
            // A moment later, not at once: the keyboard going moves the rows, and a link under the
            // finger would lose the tap; it opens first, and the keyboard goes after.
            .simultaneousGesture(TapGesture().onEnded {
                guard keyboardUp else { return }
                dismissTappedTimelineKeyboard()
            }, including: keyboardUp ? .all : .subviews)
            // Follow the user's own message and the start of a turn without redrawing ConversationView.
            .background {
                TimelineFollow(model: model) {
                    scrollState.atBottom = true
                    scrollToBottom(proxy)
                } turnStarted: {
                    if scrollState.atBottom { scrollToBottom(proxy) }
                }
            }
            // A group round's replies are rows of the group's book (ds-bot 0.3.8), not events of this
            // session, whose own turn ends at once: follow them in an isolated observer.
            .background {
                if botTimeline?.room == true {
                    GroupRelayFollow {
                        if scrollState.atBottom { scrollToBottom(proxy) }
                    }
                }
            }
            .overlay { if blank { hero(model) } }
            #if DEBUG && targetEnvironment(simulator)
            .overlay(alignment: .topLeading) {
                if let run = HistoryScrollProbe.run {
                    HistoryScrollProbe(runID: run, model: model, box: scrollBox, editing: keyboardUp || composerFocused)
                        .frame(width: 4, height: 4).allowsHitTesting(false)
                }
            }
            #endif
            .overlay(alignment: .bottomTrailing) {
                TimelineScrollButtons(
                    scrollState: scrollState,
                    blank: blank,
                    canJumpTurns: botTimeline == nil && model.turnOutline.count >= 2,
                    openTurns: { showTurns = true },
                    scrollToBottom: {
                        #if DEBUG && targetEnvironment(simulator)
                        scrollBox.historyMeter?.didTapBottom()
                        #endif
                        scrollBox.cancelRestoration()
                        scrollState.atBottom = true
                        scrollToBottom(proxy, explicit: true)
                    }
                )
            }
            // Opposite the scroll buttons: the agent's page and its background jobs, one tap from the chat.
            .overlay(alignment: .bottomLeading) {
                if !blank && (hasTools || roomId != nil) {
                    ConversationActivity(
                        sessionId: sessionId, jobs: jobs,
                        browserShown: browserBeside,
                        roomId: roomId, showsJobs: hasTools,
                        openBrowser: openBrowser,
                        openJobs: { headerSheet = .jobs }
                    )
                    // The pet starts at the bottom left too: it keeps off the chips it would cover.
                    .deskPetObstacle()
                    .padding(.leading, 16)
                    .padding(.bottom, 12)
                }
            }
            .sheet(isPresented: $showTurns) {
                TurnJumpSheet(outline: model.turnOutline) { entry in
                    showTurns = false
                    Task {
                        if let anchor = await model.anchor(of: entry) {
                            try? await Task.sleep(for: .milliseconds(80))
                            withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(anchor, anchor: .top) }
                        }
                    }
                }
            }
        }
        .background(Palette.background)
        .overlay(alignment: .bottomTrailing) {
            ChatMoodOrnamentOverlay(sessionId: sessionId, available: timelineSize)
        }
        // Above the composer: the transcript and the ✕ while the bar is held to talk.
        .overlay { VoiceHoldOverlay(voice: model.composer.voice) }
        .conversationDock {
            VStack(alignment: .leading, spacing: 0) {
                if blank && !composerFocused && model.composer.isEmpty {
                    suggestions(model).deskPetObstacle().padding(.bottom, 10)
                }
                if let accessory = bot?.accessory { accessory.deskPetObstacle().padding(.bottom, 8) }
                ComposerStatusBar(
                    model: model, keyboardUp: keyboardUp,
                    waiting: waitingInteraction(model).map { $0.isApproval ? String(localized: "等你允许") : String(localized: "等你回答") },
                    reveal: { if let waiting = waitingInteraction(model) { deferred.remove(waiting.id) } },
                    interactionArrived: interactions(model).contains { !deferred.contains($0.id) },
                    sheetUp: $inputSheetUp
                )
                .deskPetObstacle()
                if let notice = model.subagentReadOnly(parentAvailable: parentAvailable(model)) {
                    SubagentReadOnlyNotice(title: notice.title, detail: notice.detail)
                } else {
                    ComposerView(
                        model: model, context: context, pendingDraft: app.pendingDrafts[sessionId],
                        consumeDraft: { app.pendingDrafts[sessionId] = nil },
                        pendingShareFolder: app.pendingShares[sessionId]?.last?.folder,
                        takeShares: { app.takeShares(for: sessionId) },
                        pendingPrompt: app.pendingPrompts[sessionId],
                        consumePrompt: { app.pendingPrompts[sessionId] = nil },
                        focusOnAppear: app.pendingFocus.contains(sessionId),
                        consumeFocus: { app.pendingFocus.remove(sessionId) },
                        openLogExport: { headerSheet = .logExport },
                        focusChanged: { composerFocused = $0 },
                        sheetUp: $inputSheetUp,
                        voiceInFront: { voiceInFront(of: model) }
                    )
                    .allowsHitTesting(presentedInteractionId(model) == nil)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
            .readableWidth()
            // The starter prompts scroll past the dock's padding to the screen's edge, not into the
            // safe area beside it: the status bar's column on iPhone Duo unfolded, the notch's side
            // in landscape. Cut at the sides only.
            .mask { Rectangle().padding(.vertical, -200) }
        }
        .overlayPreferenceValue(DeskPetObstacles.self) { obstacles in
            if presentedInteractionId(model) == nil {
                DeskPetLayer(model: model, obstacles: obstacles, covered: inputSheetUp)
                    .id(sessionId)
            }
        }
        .modifier(DeskPetTouchTracking())
        .modifier(ComposerDrop(composer: model.composer, enabled: model.subagentReadOnly(parentAvailable: parentAvailable(model)) == nil))
    }

    private func showShare(_ model: SessionModel, from origin: ShareFocus.Origin) {
        guard self.model === model, inFront else { return }
        sharing = ShareFocus(title: app.durableTitle(of: sessionId) ?? model.title ?? String(localized: "新会话"),
                             items: model.items, running: model.running, origin: origin)
    }

    @ViewBuilder
    private func chromeSurface(_ model: SessionModel, blank: Bool, started: Bool) -> some View {
        timelineSurface(model, blank: blank)
        // Under the toolbar: what is inside an inspector's main view does not reach the navigation bar.
        .modifier(WorkbenchBeside(model: model, open: $workbenchOpen, tab: $workbenchTab, regular: workbenchBeside, inspector: !workbenchInSheet && !ThisDevice.isDuo))
        // It names the window in the iPad app switcher. Not drawn while the title is the principal
        // item; with the title moved aside for the workbench it would show as a second one.
        .modifier(WindowTitle(sessionId: sessionId, hidden: titleBesideWorkbench))
        .navigationBarTitleDisplayMode(.inline)
        .conversationBar()
        // Stated, not left to the default: the workbench's files and changes hide the bar of
        // their own stacks, and without this closing the sheet takes this bar along.
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if let openDrawer = openDrawer ?? splitSidebar.toggle {
                ToolbarItem(placement: .topBarLeading) { DrawerButton(action: openDrawer) }
            }
            if let bot {
                title { bot.title }
            }
            // As the web keeps 新会话 in its sidebar, the bar keeps it one tap away: no drawer
            // first. A blank conversation is already a new one, so it only shows on a started one.
            if started && bot == nil && !barButtonsAway {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Haptics.tap()
                        app.newSessionRequest = NewSessionRequest(workspaceId: app.workspace(of: sessionId)?.id)
                    } label: {
                        NewSessionIcon(starting: app.startingSession)
                    }
                    .disabled(app.startingSession)
                    .accessibilityLabel(app.startingSession ? Text("正在新建会话") : Text("新会话"))
                }
            }
            // A Bot's chat has the Bot's own title instead of the session's.
            if bot == nil {
                if model.subagentAddress != nil, let parent = app.sessions[sessionId]?.parentId {
                    if !barButtonsAway {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { app.open(session: parent) } label: { Image(systemName: "chevron.backward") }
                                .accessibilityLabel("返回父会话")
                        }
                    }
                    title { SubagentSwitcher(sessionId: sessionId) }
                } else if blank || (!model.loaded && app.sessions[sessionId]?.blank == true) {
                    ToolbarItem(placement: .principal) { ModelPicker(model: model, context: context) }
                } else {
                    title {
                        SessionTitleMenu(
                            // 新会话 sits beside the drawer button on every started conversation,
                            // so on a phone the title always makes room for it.
                            sessionId: sessionId, streamTitle: model.title, catalog: presets, crowded: true,
                            modelSummary: context.modelSummary(model),
                            chooseModel: { headerSheet = .model },
                            shareImage: { showShare(model, from: .conversation) },
                            chooseVoice: { headerSheet = .voice },
                            chooseUsageObservation: { headerSheet = .usageObservation }
                        ) { headerSheet = .logExport }
                    }
                }
            }
            if !blank && !barButtonsAway {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    // A Bot runs no subagents of DSH's, its scheduled tasks are on its own page, and
                    // its background jobs float over the chat's foot.
                    if bot == nil { SessionHeaderActions(sessionId: sessionId) { headerSheet = $0 } }
                    if let menu = bot?.menu {
                        // A group chat has no workbench of its own, only its members' browsers and its own.
                        menu(model, hasTools ? BotChatTools(toggleWorkbench: toggleWorkbench, openBrowser: openBrowser)
                            : roomId != nil ? BotChatTools(toggleWorkbench: nil, openBrowser: openBrowser) : nil)
                    }
                    // A Bot's chat keeps its bar to the title and its menu: the workbench is in the menu.
                    if bot == nil {
                        Button(action: toggleWorkbench) { Image(systemName: "apple.terminal") }
                            .accessibilityLabel("工作台")
                    }
                }
            }
        }
        .environment(\.conversationActions, ConversationActions(actionsBox, .init(
            openChanges: { openWorkbench(.changes) },
            openBrowser: openBrowser,
            regenerate: { source in
                Task { await model.regenerate(source) { self.model === model && self.inFront } }
            },
            shareImage: { source in showShare(model, from: .reply(source)) },
            fork: { turn in
                Task { await app.fork(session: sessionId, atSeq: model.forkBoundary(turn: turn), from: .turn) }
            },
            quote: quoteAction(model),
            send: quoteAction(model) == nil ? nil : { text in model.composer.send(prompt: text) },
            revealQuestion: { deferred.remove("q-\($0)") },
            present: { item in
                // The timeline stays usable behind an approval: what is waiting steps aside, one tap away.
                deferred.formUnion(interactions(model).map(\.id))
                detail = item
            }
        )))
    }

    @ViewBuilder
    private func content(_ model: SessionModel) -> some View {
        let blank = isBlank(model)
        // A conversation that has started: the bar carries its title menu, not the model picker.
        let started = !blank && model.subagentAddress == nil && !(!model.loaded && app.sessions[sessionId]?.blank == true)
        chromeSurface(model, blank: blank, started: started)
        // Over the conversation on a phone, beside it where there is room.
        .sheet(isPresented: workbenchShown(!workbenchBeside)) {
            WorkbenchView(model: model, tab: $workbenchTab) { workbenchOpen = false }
                .presentationDetents([.large])
                .presentationCornerRadius(36)
                // A pull over the terminal is meant for its scrollback; ✕ closes the sheet.
                .interactiveDismissDisabled(workbenchTab == .terminal)
        }
        .fullScreenCover(isPresented: Binding(get: { fullBrowser != nil }, set: { if !$0 { fullBrowser = nil } })) {
            if let fullBrowser {
                FullScreenBrowser(model: fullBrowser, roomId: roomId) {
                    // The chat's picture of the page is taken while the page is still on screen.
                    fullBrowser.thumbnailStale(settle: 0)
                    self.fullBrowser = nil
                }
            }
        }
        // The split view's list makes way for the workbench where the two do not both fit beside the
        // conversation, and comes back as the workbench closes or the room is there again
        // (`WorkbenchRoom`). Said by the conversation on screen only: one pushed over another (a
        // Bot's chat over a group) speaks for the list while it is on top, and the one under it
        // says again as it comes back.
        .onChange(of: workbenchOpen) { _, open in
            shareRoom()
            if inFront { open ? openWorkbenches?.opened(sessionId) : openWorkbenches?.closed(sessionId) }
        }
        .onChange(of: splitSidebar.roomCheck) { shareRoom() }
        .onAppear {
            inFront = true
            // iPhone Duo: open again what the fold closed by making the page again (`OpenWorkbenches`).
            if workbenchOpen { openWorkbenches?.opened(sessionId) } else if openWorkbenches?.takeBack(sessionId) == true { workbenchOpen = true }
            shareRoom()
        }
        .onDisappear {
            inFront = false
            if workbenchOpen { openWorkbenches?.closed(sessionId) }
        }
        .onChange(of: splitSidebar.listBack) { if inFront, workbenchOpen, workbenchBeside { workbenchOpen = false } }
        .onChange(of: workbenchTab) { _, tab in WorkbenchTab.last = tab }
        .focusedSceneValue(\.workbenchCommands, WorkbenchCommands(workbenchCommandsBox, available: !blank && hasTools, toggle: toggleWorkbench, open: openWorkbench))
        // The sheet leaves the background live, so the composer keeps its focus and the
        // keyboard would stay over the sheet; an answer comes first.
        .onChange(of: presentedInteractionId(model)) { _, id in if id != nil { dismissKeyboard() } }
        // An approval or question arriving: the one alert-like tap (as the web's warning tone).
        .onChange(of: waitingInteraction(model)?.id) { old, new in
            if let new, new != old { Haptics.warning() }
        }
        .onChange(of: pendingApprovalIds, initial: true) { _, ids in
            if ids.isEmpty { approvalBatch = [] } else { approvalBatch.formUnion(ids) }
        }
        .task(id: app.questionRequests[sessionId]?.map(\.eventId)) { model.syncQuestionWaits() }
        .cardSheet(item: interactionBinding(model), isCard: \.isCard) { sheet(for: $0, model) }
        .sheet(isPresented: $showNewWorkspace) { NewWorkspaceView() }
        .sheet(isPresented: $showDeepSeekImport) { DeepSeekImportSheet(workspaceId: app.workspace(of: sessionId)?.id) }
        .sheet(item: $headerSheet) { sheet in
            Group {
                switch sheet {
                case .subagents: SubagentCatalogSheet(rootId: sessionId)
                case .jobs: JobsSheet(sessionId: sessionId, jobs: jobs)
                case .reminders:
                    SheetStack {
                        SchedulesView(sessionId: sessionId) { id in
                            headerSheet = nil
                            selection = id
                        }
                    }
                    .environment(\.systemLists, true)
                case .logExport: SessionLogExportSheet(sessionId: sessionId)
                case .voice:
                    SheetStack { VoicePickerPage(owner: .session(sessionId)) }
                        .settingsStyle()
                case .model: ModelSearchSheet(model: model, context: context)
                case .usageObservation:
                    SheetStack { FreeHandObservationPage(sessionId: sessionId) }
                        .settingsStyle()
                }
            }
            .sheetNotices()
        }
        .sheet(item: $sharing) { focus in
            SheetStack {
                ConversationShareSheet(snapshot: focus).id(focus.id)
            }
            .sheetNotices()
        }
        .alert("出错了", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.error ?? "")
        }
        .environment(\.fileLinkScope, FileLinkScope(sessionId: sessionId, root: model.workingDirectory))
        .modifier(BrowserLinkScope(sessionId: sessionId, roomId: roomId, beside: browserBeside))
        .environment(\.sessionModel, model)
    }

    /// The bar's buttons are taken off it for the time the app is out of sight. iPhone Duo open shows
    /// the bar buttons of a split view's detail in the column at its trailing edge. Off screen, iOS
    /// draws the app folded and open again for the app switcher, and the buttons that column had
    /// come back faded and take no tap, until another conversation is opened. Put on the bar again
    /// as the app comes back, they are new to the column, which shows them as they are.
    private var barButtonsAway: Bool { ThisDevice.isDuo && scenePhase == .background }

    // MARK: Workbench

    /// The title in the bar. The bar runs over the workbench too: centred, the title would sit on the
    /// column's edge, so beside the workbench it is at the leading side, at its full length, where the
    /// bar gives an item only what it asks for (without that a Bot's name is squeezed out and only its
    /// avatar is left). Two items, not one moved between the two places: moved back to the centre, the
    /// bar kept the width it had beside the buttons there, and the title stayed a sliver showing
    /// 「⌄ …」 (iPadOS 27, an open iPhone Duo) until another conversation was opened.
    @ToolbarContentBuilder
    private func title(@ViewBuilder _ content: () -> some View) -> some ToolbarContent {
        if titleBesideWorkbench {
            ToolbarItem(placement: .topBarLeading) { content().fixedSize(horizontal: true, vertical: false) }
        } else {
            ToolbarItem(placement: .principal) { content() }
        }
    }

    /// The workbench opens beside the conversation where there is room, over it otherwise: in a
    /// compact width, on a page pushed where it cannot be beside (`workbenchInSheet`), and in a
    /// split view too narrow for it even with the list away (`WorkbenchRoom`).
    private var workbenchBeside: Bool { sizeClass == .regular && !workbenchInSheet && splitSidebar.fit != .sheet }

    /// The list away while the workbench is open beside the conversation and would crowd it,
    /// back otherwise. A list the user put away stays away (`MainView.giveRoomBack`).
    private func shareRoom() {
        guard inFront else { return }
        if workbenchOpen, workbenchBeside, splitSidebar.fit == .listAway {
            splitSidebar.makeRoom()
        } else {
            splitSidebar.giveRoomBack()
        }
    }

    private var titleBesideWorkbench: Bool { workbenchBeside && workbenchOpen }

    /// The workbench's browser is already on screen beside the conversation.
    private var browserBeside: Bool { workbenchBeside && workbenchOpen && workbenchTab == .browser }

    /// The conversation's tools (workbench, browser, background jobs) are reachable here: DSH's own
    /// conversations and a Bot's chat, not a group's session.
    private var hasTools: Bool { bot?.tools ?? true }

    /// A group chat: it shows its members' browsers and its own (`GroupBrowsers`).
    private var roomId: String? { bot?.roomId }

    /// From the chat the browser opens full screen, the page alone: the workbench's other tabs are not
    /// what the user came for. A subagent's page is its parent conversation's, a Bot's chat's the Bot's.
    /// A group chat's opens on the browser its picture shows, the one used last; with none used yet,
    /// on the group's own.
    private func openBrowser() {
        dismissKeyboard()
        if let roomId, let latest = GroupBrowsers.latest(GroupBrowsers.list(roomId: roomId, in: app)) {
            fullBrowser = latest.model
            return
        }
        BrowserOwnership.open(sessionId, in: app) { fullBrowser = $0 }
    }

    private func openWorkbench(_ tab: WorkbenchTab) {
        workbenchTab = tab
        workbenchOpen = true
    }

    private func toggleWorkbench() {
        // Where it was left, which may have been in another conversation since this one was made.
        if !workbenchOpen { workbenchTab = .last }
        workbenchOpen.toggle()
    }

    /// One state, shown in whichever place the width calls for.
    private func workbenchShown(_ here: Bool) -> Binding<Bool> {
        Binding(get: { here && workbenchOpen }, set: { if !$0 { workbenchOpen = false } })
    }

    /// Quoting puts text in the draft (`MessageQuotes`): not offered where there is no input.
    private func quoteAction(_ model: SessionModel) -> ((String) -> Void)? {
        guard model.subagentReadOnly(parentAvailable: parentAvailable(model)) == nil else { return nil }
        return { text in
            model.composer.addQuote(text)
            Haptics.tap()
        }
    }

    /// A continuable child takes messages only through a live parent Agent.
    private func parentAvailable(_ model: SessionModel) -> Bool {
        guard let parent = model.subagentAddress?["parentSessionId"].string else { return true }
        return app.sessions[parent]?.agentAvailable ?? false
    }

    // MARK: New conversation

    private func hero(_ model: SessionModel) -> some View {
        let showsHeadline = !keyboardUp && min(heroHeight, heroFold ?? .infinity) >= 220
        return VStack(spacing: 14) {
            if showsHeadline {
                // The web's headline (`conversation.hero.headline`), so both shells greet the same way.
                Text("探索未至之境").font(.system(size: 34, weight: .bold)).foregroundStyle(Palette.ink)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .accessibilityAddTraits(.isHeader)
            }
            // Side by side while both fit; a narrow window (iPhone Duo closed, Split View) stacks them
            // instead of folding a name onto two lines.
            RowOrColumn(spacing: 8) {
                Menu {
                    Section("工作区") {
                        ForEach(app.workspaces) { workspace in
                            Button { if workspace.id != app.workspace(of: sessionId)?.id { switchWorkspace(workspace) } } label: {
                                if workspace.id == app.workspace(of: sessionId)?.id { Label(workspace.displayTitle, systemImage: "checkmark") } else { Text(workspace.displayTitle) }
                            }
                        }
                    }
                    Button { showNewWorkspace = true } label: { Label("添加工作区", systemImage: "folder.badge.plus") }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder").foregroundStyle(Palette.secondary)
                        Text(app.workspace(of: sessionId)?.displayTitle ?? String(localized: "选择工作区")).foregroundStyle(Palette.ink).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 36)
                    .background(Palette.field, in: Capsule())
                    .hitTarget()
                }
                .accessibilityLabel(Text("工作区：\(app.workspace(of: sessionId)?.displayTitle ?? "")"))
                AgentPresetChip(sessionId: sessionId, catalog: presets)
            }
            .padding(.top, 6)
        }
        .padding(.horizontal, 24)
        // Centred in what is above the fold, when there is one.
        .frame(maxWidth: .infinity, maxHeight: heroFold ?? .infinity)
        .frame(maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .onTapGesture { dismissKeyboard() }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { LayoutLoopGuard.tick("ConversationHero.height"); heroHeight = $0 }
        .onGeometryChange(for: CGFloat?.self) { proxy in
            proxy.fold.flatMap { $0.width > $0.height ? $0.minY : nil }
        } action: { heroFold = $0 }
        .animation(.snappy(duration: 0.2), value: showsHeadline)
    }

    /// Starter prompts; a tap fills the input, to send as is or to change first.
    private func suggestions(_ model: SessionModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    Haptics.tap()
                    showDeepSeekImport = true
                } label: {
                    Label("导入 DeepSeek 会话", systemImage: "square.and.arrow.down")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Palette.onInk)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 40)
                        .background(Palette.ink, in: Capsule())
                        .hitTarget()
                }
                ForEach(Self.suggestions, id: \.self) { text in
                    Button {
                        Haptics.tap()
                        model.composer.text = text
                        model.composer.requestFocus()
                    } label: {
                        Text(text).font(.subheadline).foregroundStyle(Palette.ink.opacity(0.85))
                            .padding(.horizontal, 16)
                            .frame(minHeight: 40)
                            .overlay(Capsule().strokeBorder(Palette.control))
                            .hitTarget()
                    }
                }
            }
            .padding(.horizontal, 4)
        }
        .scrollClipDisabled()
    }

    /// What it can do as an assistant on this phone: device capabilities, a mini app, another app
    /// through phone control, a scheduled task. Each one works when sent as is; a capability that is
    /// switched off, or phone control not set up, gets the agent's answer saying where to turn it on.
    private static var suggestions: [String] {
        [
            String(localized: "看看我今天有什么安排"),
            String(localized: "帮我做一个记账小工具"),
            String(localized: "打开淘宝，看看我的快递到哪了"),
            String(localized: "每天早上 8 点给我整理一份新闻早报"),
            String(localized: "20 分钟后提醒我关火"),
            String(localized: "附近有什么好吃的"),
        ]
    }

    // MARK: Approvals and questions

    enum Interaction: Identifiable {
        case approval(PendingApproval)
        case question(PendingQuestion)
        /// Not waiting for anyone, but it shares the one sheet: an approval takes its place, and it comes back after.
        case detail(TimelineDetail)
        var id: String {
            switch self {
            case .approval(let approval): "a-\(approval.id)"
            case .question(let question): "q-\(question.id)"
            case .detail(let detail): "d-\(detail.id)"
            }
        }
        var isApproval: Bool { if case .approval = self { true } else { false } }
        var isCard: Bool { if case .detail = self { false } else { true } }
    }

    /// Approvals before questions, oldest first, as the web composer takeover orders them.
    private func presentedInteractionId(_ model: SessionModel) -> String? {
        interactions(model).first { !deferred.contains($0.id) }?.id
    }

    private func interactions(_ model: SessionModel) -> [Interaction] {
        (app.approvals[sessionId] ?? []).map(Interaction.approval) + model.questions.map(Interaction.question)
    }

    private func waitingInteraction(_ model: SessionModel) -> Interaction? {
        interactions(model).first { deferred.contains($0.id) }
    }

    private func interactionBinding(_ model: SessionModel) -> Binding<Interaction?> {
        Binding(
            get: { inputSheetUp ? nil : interactions(model).first { !deferred.contains($0.id) } ?? detail.map(Interaction.detail) },
            set: { value in
                guard value == nil else { return }
                // Swiped away while still pending: keep it behind the 「等你允许」 line.
                if let shown = interactions(model).first(where: { !deferred.contains($0.id) }) { deferred.insert(shown.id) } else { detail = nil }
            }
        )
    }

    @ViewBuilder
    private func sheet(for interaction: Interaction, _ model: SessionModel) -> some View {
        switch interaction {
        case .approval(let approval):
            ApprovalSheet(approval: approval, call: model.toolCall(approval.callId), position: approvalPosition(approval)) { allow in
                Task { await app.answerApproval(approval, session: sessionId, allow: allow) }
            }
        case .question(let question):
            if let review = question.planReview {
                PlanReviewSheet(model: model, question: question, review: review)
            } else {
                QuestionSheet(model: model, question: question)
            }
        case .detail(.tool(let call)):
            ToolDetailSheet(call: call, model: model)
        case .detail(.reasoning(let id, let text)):
            ReasoningSheet(id: id, text: text, model: model)
        case .detail(.usage(let usage)):
            TurnUsageSheet(usage: usage)
        case .detail(.text(let text)):
            SelectTextSheet(text: text, quote: quoteAction(model))
        }
    }

    private var pendingApprovalIds: [String] { (app.approvals[sessionId] ?? []).map(\.id) }

    /// Counts up through the batch: an answered approval still counts, so 「1/3」 moves on to 「2/3」.
    private func approvalPosition(_ approval: PendingApproval) -> (current: Int, total: Int)? {
        let pending = pendingApprovalIds
        let total = max(approvalBatch.count, pending.count)
        guard total > 1, let index = pending.firstIndex(of: approval.id) else { return nil }
        return (total - pending.count + index + 1, total)
    }
}

/// Hosts the mood ornament in its own view so `@AppStorage` (which listens to every write in
/// `UserDefaults.standard`) and `botOwning(sessionId)` never invalidate `ConversationView`.
private struct ChatMoodOrnamentOverlay: View {
    @Environment(AppModel.self) private var app
    @Environment(\.botComposer) private var botComposer
    @AppStorage("dsh.chat.mood.ornamentVisible") private var moodOrnamentVisible = true
    let sessionId: String
    let available: CGSize

    private var botID: String? {
        switch botComposer {
        case .bot(let id): id
        case .room: nil
        case nil: app.botTeam.botOwning(sessionId)?.id
        }
    }

    var body: some View {
        if moodOrnamentVisible, ChatPlugin.mood.enabled(in: app.plugins), let botID {
            ChatMoodOrnament(sessionID: sessionId, botID: botID, available: available)
                .id(sessionId)
        }
    }
}

/// Keeps the timeline at its end while the reader is there (C-12): within 25 pt of the
/// bottom counts as following, and growth then scrolls along; scrolling up lets go.
/// iOS 17 has no scroll geometry: the view stays where the anchor leaves it.
/// A long timeline opens at its end and grows from there; a short one sits at the top.
/// iOS 17 has only the one anchor, for every role (`TimelineRows` keeps a short timeline right under it).
struct TimelineAnchor: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .sizeChanges)
                .defaultScrollAnchor(.top, for: .alignment)
        } else {
            content.defaultScrollAnchor(.bottom)
        }
    }
}

/// What a timeline's scroll view holds: its rows, one under another, as the scroll view itself
/// lays them out. Before iOS 18 they stand in a space never shorter than the room they scroll in.
/// With the bottom anchor of that time (`TimelineAnchor`), rows that do not fill the screen are
/// placed at its foot by SwiftUI at every change of their height, and put back at the top by
/// the scroll view in the same pass, which SwiftUI does not hear of: the rows are drawn at the
/// top and take their taps where they would be at the foot (a step tapped open could not be
/// tapped again, nor anything in a short conversation once a reply had come) until a drag
/// brings the two together. Filled out to the room, the foot is where the rows already end.
struct TimelineRows<Rows: View>: View {
    @ViewBuilder let rows: Rows

    var body: some View {
        if #available(iOS 18.0, *) {
            rows
        } else {
            ZStack(alignment: .top) {
                Color.clear.containerRelativeFrame(.vertical)
                // At their own height: the stack would share the whole room out among them.
                VStack { rows }.fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct BottomFollow: ViewModifier {
    @Binding var atBottom: Bool
    /// Scroll to the end: at once as the timeline grows, animated as the room for it shrinks.
    let follow: (_ animated: Bool) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: Metrics.self) { geometry in
                // Compare only coarse layout state and the bottom threshold so ordinary
                // scrolling does not fire main-thread SwiftUI actions on every pixel.
                let distance = geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY
                return Metrics(
                    contentHeight: Int(geometry.contentSize.height.rounded()),
                    viewportHeight: Int(geometry.containerSize.height.rounded()),
                    bottomInset: Int(geometry.contentInsets.bottom.rounded()),
                    nearBottom: distance <= Self.threshold
                )
            } action: { old, new in
                if new.contentHeight > old.contentHeight, old.nearBottom {
                    follow(false)
                } else if atBottom, new.contentHeight == old.contentHeight,
                          (new.viewportHeight < old.viewportHeight || new.bottomInset > old.bottomInset), !new.nearBottom {
                    // The end moved out of sight though nothing was added: the room for the
                    // timeline shrank (the keyboard came up, the input grew). Keep following.
                    follow(true)
                } else if atBottom != new.nearBottom {
                    atBottom = new.nearBottom
                }
            }
        } else {
            content
        }
    }

    private static let threshold: CGFloat = 25

    private struct Metrics: Equatable {
        var contentHeight: Int
        var viewportHeight: Int
        var bottomInset: Int
        var nearBottom: Bool
    }
}

/// Same bottom-follow behavior as `BottomFollow`, writing directly into an isolated
/// `@Observable` `TimelineScrollState` so crossing the 25 pt bottom threshold never
/// invalidates `ConversationView` or its timeline during scrolling.
private struct TimelineBottomFollow: ViewModifier {
    let scrollState: TimelineScrollState
    let box: TimelineScroll.Box
    let follow: (_ animated: Bool) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: TimelineViewport.self) { geometry in
                let distance = geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY
                return TimelineViewport(
                    contentHeight: Int(geometry.contentSize.height.rounded()),
                    viewportHeight: Int(geometry.containerSize.height.rounded()),
                    bottomInset: Int(geometry.contentInsets.bottom.rounded()),
                    nearBottom: distance <= Self.threshold
                )
            } action: { old, new in
                guard !box.restoring else { return }
                switch new.action(from: old, atBottom: scrollState.atBottom, canFollow: box.canFollow) {
                case .followContent: follow(false)
                case .followViewport: follow(true)
                case .trackPosition:
                    if scrollState.atBottom != new.nearBottom { scrollState.atBottom = new.nearBottom }
                }
            }
        } else {
            content
        }
    }

    private static let threshold: CGFloat = 25
}

/// Lets a row keep the reader's place after the rows above it change.
struct TimelineScroll: Equatable {
    final class Box {
        @MainActor weak var scrollView: UIScrollView? {
            didSet { if oldValue !== scrollView { sentinel?.watchViewport() } }
        }
        private let anchors = NSMapTable<NSString, UIView>(keyOptions: .strongMemory, valueOptions: .weakMemory)
        private var observation: NSKeyValueObservation?
        private var adjustment: UUID?
        var restoring: Bool { adjustment != nil }

        @MainActor
        var canFollow: Bool {
            guard !restoring else { return false }
            guard let scrollView else { return true }
            return !scrollView.isTracking && !scrollView.isDragging && !scrollView.isDecelerating
        }

        @MainActor
        func cancelRestoration() {
            if let adjustment { clearAdjustment(adjustment) }
        }
        @MainActor weak var sentinel: HistorySentinel?

        // A new edge distinguishes leaving and re-entering the same page even
        // when SwiftUI coalesces the two changes into a single update.
        struct Offer: Equatable {
            let page: SessionModel.OlderPage
            let edge = UUID()
        }
        private let published = Tracked<Offer?>(nil)
        private var current: Offer?
        var historyOffer: Offer? { published.value }

        @MainActor
        private var visiblePage: SessionModel.OlderPage? {
            guard !restoring, let scrollView, scrollView.window != nil,
                  let sentinel, sentinel.window === scrollView.window, let page = sentinel.page,
                  let rect = position(of: sentinel, in: scrollView) else { return nil }
            let inset = scrollView.adjustedContentInset
            let top = scrollView.bounds.minY + inset.top
            let bottom = scrollView.bounds.maxY - inset.bottom
            return top < bottom && rect.maxY > top && rect.minY < bottom ? page : nil
        }

        @MainActor
        func refreshHistoryOffer() {
            let visible = visiblePage
            guard current?.page != visible else { return }
            current = visible.map { Offer(page: $0) }
            // UIKit can report this edge during a SwiftUI layout/update pass.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.published.value = self.current
            }
        }

        @MainActor
        func canLoadOlder(_ offer: Offer, in model: SessionModel) -> Bool {
            refreshHistoryOffer()
            return current == offer && model.automaticHistoryPage == offer.page
        }

        @MainActor
        var canPrependHistory: Bool {
            // A detached scroll view has no reading position to protect.
            scrollView?.window == nil || canFollow
        }

        #if DEBUG && targetEnvironment(simulator)
        weak var historyMeter: HistoryScrollProbe.Meter?

        @MainActor
        func adjustedRowY(_ key: NSString, in scroll: UIScrollView) -> CGFloat? {
            guard !restoring, let view = anchors.object(forKey: key) else { return nil }
            return position(of: view, in: scroll)?.minY
        }
        #endif

        @MainActor
        func track(_ view: UIView, id: String) { anchors.setObject(view, forKey: id as NSString) }

        @MainActor
        func untrack(_ view: UIView, id: String) {
            let key = id as NSString
            if anchors.object(forKey: key) === view { anchors.removeObject(forKey: key) }
        }

        @MainActor
        private func position(of view: UIView, in scroll: UIScrollView) -> CGRect? {
            guard view.isDescendant(of: scroll), view.bounds.height > 0 else { return nil }
            return view.convert(view.bounds, to: scroll)
        }

        @MainActor
        func preservePosition() {
            guard let scrollView else { return }
            let height = scrollView.contentSize.height
            let offset = scrollView.contentOffset.y
            let inset = scrollView.adjustedContentInset
            let top = offset + inset.top
            let bottom = offset + scrollView.bounds.height - inset.bottom
            var rowKey: NSString?
            var rowY = CGFloat.infinity
            let keys = anchors.keyEnumerator()
            while let key = keys.nextObject() as? NSString {
                if let candidate = anchors.object(forKey: key), let bounds = position(of: candidate, in: scrollView), bounds.maxY > top,
                   bounds.minY < bottom, bounds.minY < rowY {
                    rowY = bounds.minY
                    rowKey = key
                }
            }
            let id = UUID()
            let initialRowY = rowY
            let initialRowKey = rowKey
            #if DEBUG && targetEnvironment(simulator)
            historyMeter?.willPrepend(in: scrollView, key: initialRowKey, y: initialRowY)
            #endif
            adjustment = id
            refreshHistoryOffer()
            observation = scrollView.observe(\.contentSize, options: [.new]) { [weak self, weak scrollView] _, _ in
                // A content-size notification can arrive inside layout. Restore after UIKit
                // has finished laying out the new rows and adjusting its own anchor.
                DispatchQueue.main.async {
                    guard let self, let scrollView, self.scrollView === scrollView, self.adjustment == id else { return }
                    let delta = scrollView.contentSize.height - height
                    let rowDelta = initialRowKey.flatMap { self.anchors.object(forKey: $0) }
                        .flatMap { self.position(of: $0, in: scrollView) }.map { $0.minY - initialRowY }
                    guard abs(delta) > 0.5 || abs(rowDelta ?? 0) > 0.5 else { return }
                    defer { self.clearAdjustment(id) }
                    let inset = scrollView.adjustedContentInset
                    let minimum = -inset.top
                    let maximum = max(minimum, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
                    let y = min(maximum, max(minimum, offset + (rowDelta ?? delta)))
                    if abs(scrollView.contentOffset.y - y) > 0.5 {
                        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.clearAdjustment(id) }
        }

        @MainActor
        private func clearAdjustment(_ id: UUID) {
            guard adjustment == id else { return }
            adjustment = nil
            observation = nil
            refreshHistoryOffer()
        }
    }

    fileprivate let box: Box
    /// Where the visible timeline starts on screen, below the top bar.
    let top: CGFloat
    let height: CGFloat

    /// Outside a timeline. Every such value shares one box, so the environment's default is
    /// the same value each time it is read.
    init() {
        box = Self.unset
        top = 0
        height = 0
    }

    private static let unset = Box()

    init(_ box: Box, top: CGFloat, height: CGFloat) {
        self.box = box
        self.top = top
        self.height = height
    }

    @MainActor
    func preservePosition() { box.preservePosition() }

    @MainActor
    func track(_ view: UIView, id: String) { box.track(view, id: id) }

    @MainActor
    func untrack(_ view: UIView, id: String) { box.untrack(view, id: id) }

    func containsVertically(_ frame: CGRect) -> Bool {
        height > 0 && frame.maxY > top && frame.minY < top + height
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.box === rhs.box && lhs.top == rhs.top && lhs.height == rhs.height }
}

private struct TimelineRowAnchor: UIViewRepresentable {
    @Environment(\.timelineScroll) private var scroll
    let id: String

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        if let detach = context.coordinator.detach { detach(view) }
        let scroll = scroll
        let id = id
        scroll.track(view, id: id)
        context.coordinator.detach = { scroll.untrack($0, id: id) }
    }

    final class Coordinator {
        var detach: (@MainActor (UIView) -> Void)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.detach?(view) }
}

struct TimelineScrollAttachment: UIViewRepresentable {
    let box: TimelineScroll.Box
    var state: TimelineScrollState? = nil
    var follow: (() -> Void)? = nil

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.box = box
        view.state = state
        view.follow = follow
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.state = state
        view.follow = follow
    }

    final class Probe: UIView {
        weak var box: TimelineScroll.Box?
        weak var state: TimelineScrollState?
        var follow: (() -> Void)?
        private var observations: [NSKeyValueObservation] = []
        private var lastViewport: TimelineViewport?
        private var scheduled = false

        private func viewport(_ scroll: UIScrollView) -> TimelineViewport {
            let height = scroll.contentSize.height
            let inset = scroll.adjustedContentInset.bottom
            return TimelineViewport(contentHeight: Int(height.rounded()),
                                    viewportHeight: Int(scroll.bounds.height.rounded()),
                                    bottomInset: Int(inset.rounded()),
                                    nearBottom: height + inset - scroll.bounds.maxY <= 25)
        }

        // iOS 17 has no onScrollGeometryChange. Coalesce UIKit notifications
        // and only publish threshold crossings after the current layout pass.
        private func watchLegacyViewport(_ scroll: UIScrollView) {
            guard state != nil else { return }
            lastViewport = viewport(scroll)
            observations = [
                scroll.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in self?.scheduleCheck() },
                scroll.observe(\.contentSize, options: [.new]) { [weak self] _, _ in self?.scheduleCheck() },
                scroll.observe(\.contentInset, options: [.new]) { [weak self] _, _ in self?.scheduleCheck() },
                scroll.observe(\.bounds, options: [.new]) { [weak self] _, _ in self?.scheduleCheck() }
            ]
        }

        private func scheduleCheck() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                guard self.window != nil, let box = self.box, let state = self.state,
                      let scroll = box.scrollView else { return }
                let current = self.viewport(scroll)
                let previous = self.lastViewport ?? current
                self.lastViewport = current
                guard !box.restoring else { return }
                switch current.action(from: previous, atBottom: state.atBottom, canFollow: box.canFollow) {
                case .followContent, .followViewport: self.follow?()
                case .trackPosition:
                    if state.atBottom != current.nearBottom { state.atBottom = current.nearBottom }
                }
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observations.removeAll()
            guard window != nil else { return }
            var parent = superview
            while let current = parent {
                if let scrollView = current as? UIScrollView {
                    box?.scrollView = scrollView
                    if #unavailable(iOS 18.0) { watchLegacyViewport(scrollView) }
                    return
                }
                parent = current.superview
            }
        }
    }
}

extension EnvironmentValues {
    /// Set by the split view: what a conversation in its detail can do with the sidebar.
    @Entry var splitSidebar = SplitSidebar()
    /// A conversation pushed onto a tab's stack on iPhone Duo (a Bot's chat, a group): no
    /// inspector, and the workbench comes up as a sheet. Open, the Duo keeps a column at its
    /// trailing edge for the system's controls, and there an inspector on a pushed page keeps the
    /// push from showing at all (the path takes it, the list stays on screen, a link to it reports
    /// no destination); the workbench beside it, with stacks of its own, takes the page away too.
    @Entry var workbenchInSheet = false
    /// iPhone Duo: the conversations with the workbench open, kept above the tab view a fold makes
    /// again (`OpenWorkbenches`). Nil elsewhere.
    @Entry var openWorkbenches: OpenWorkbenches?
    @Entry var timelineScroll = TimelineScroll()
    /// The user's own messages in a Bot's chat, in the Bot's colour; nil keeps the plain bubble.
    @Entry var userBubbleTint: BubbleTint?
}

/// iPhone Duo folded or opened makes its tab view again (`MainView.tabLayout`), and every page in
/// it: the workbench, open or not as a state of the conversation's page, was closed by the fold.
/// What is open on screen is counted here, outside the tab view, and the page the fold makes again
/// opens its workbench again: as a sheet folded, beside the conversation open, the way an iPad
/// window narrowed and widened keeps it.
@MainActor final class OpenWorkbenches {
    /// Pages on screen with the workbench open, by conversation. Counted: the page made again can
    /// open it before the one it takes the place of has gone.
    private var open: [String: Int] = [:]
    /// Open as the fold came: the page of each, made again, opens it once.
    private var carried: Set<String> = []

    func opened(_ sessionId: String) { open[sessionId, default: 0] += 1 }

    func closed(_ sessionId: String) {
        guard let count = open[sessionId] else { return }
        open[sessionId] = count > 1 ? count - 1 : nil
    }

    /// The fold is about to make the pages again.
    func carry() { carried = Set(open.keys) }

    /// A page come on screen: whether its workbench was open as the fold came.
    func takeBack(_ sessionId: String) -> Bool { carried.remove(sessionId) != nil }
}

/// A bubble's fill and the text that reads on it.
struct BubbleTint: Equatable {
    var fill: Color
    var text: Color
}

/// The user's side of a chat, one look wherever a message of theirs shows: what they typed, an
/// answer to a question card, an earlier part of a Bot's chat, a word added to a group's round.
/// In a Bot's chat it takes the colour the Bot was given (`userBubbleTint`).
private struct UserBubbleStyle: ViewModifier {
    @Environment(\.userBubbleTint) private var tint

    func body(content: Content) -> some View {
        content
            // `.primary` is the inherited style: a plain bubble stays as it was.
            .foregroundStyle(tint.map { AnyShapeStyle($0.text) } ?? AnyShapeStyle(.primary))
            .background(tint?.fill ?? Palette.bubble, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

extension View {
    /// A message of the user's (`UserBubbleStyle`); the padding is the caller's.
    func userBubble() -> some View { modifier(UserBubbleStyle()) }
}

/// Actions a reply offers below it, provided by the conversation.
///
/// The closures are made again on every pass of the conversation's body. Handed down as plain
/// values they made every row that reads them (each bubble, each reply) redraw with the
/// conversation, a dozen times a second while a reply runs. So they sit in a box the
/// conversation keeps for its whole life: two values are equal when they share that box and
/// offer the same actions, and a row always calls the latest closures.
@dynamicMemberLookup
struct ConversationActions: Equatable {
    struct Handlers {
        var openChanges: () -> Void = {}
        /// The workbench's browser, which the agent's browser tool drives.
        var openBrowser: () -> Void = {}
        var regenerate: (RegenerationSource) -> Void = { _ in }
        /// 「分享为图片」, starting from a reply's round; nil where the conversation offers none (a Bot's chat).
        var shareImage: ((TimelineItem?) -> Void)?
        var fork: (Int) -> Void = { _ in }
        /// Quote text into the composer (`MessageQuotes`); nil where nothing can be sent (a read-only child).
        var quote: ((String) -> Void)?
        /// Send a message as the user, as the composer does (a card's 「继续」); nil where nothing can be sent.
        var send: ((String) -> Void)?
        /// Bring a question swiped away back up, from its tool row.
        var revealQuestion: (String) -> Void = { _ in }
        /// Open what a row holds in the conversation's sheet.
        var present: (TimelineDetail) -> Void = { _ in }
    }

    final class Box {
        var handlers = Handlers()
    }

    private let box: Box
    /// What a row draws differently for: whether it offers 「引用」 and 「分享为图片」.
    private let quotes: Bool
    private let shares: Bool

    /// No conversation around: nothing to ask of it. Every such value shares one box, so
    /// the environment's default is the same value each time it is read.
    init() {
        box = Self.unset
        quotes = false
        shares = false
    }

    private static let unset = Box()

    /// The conversation's latest handlers, put in the box it keeps.
    init(_ box: Box, _ handlers: Handlers) {
        box.handlers = handlers
        self.box = box
        quotes = handlers.quote != nil
        shares = handlers.shareImage != nil
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<Handlers, Value>) -> Value { box.handlers[keyPath: keyPath] }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.box === rhs.box && lhs.quotes == rhs.quotes && lhs.shares == rhs.shares }
}

/// What a row of the timeline opens.
enum TimelineDetail: Identifiable {
    case tool(ToolCall)
    case reasoning(id: String, text: String)
    case usage(TurnUsage)
    case text(String)

    var id: String {
        switch self {
        case .tool(let call): "tool-\(call.id)"
        case .reasoning(let id, _): "reasoning-\(id)"
        case .usage: "usage"
        case .text: "text"
        }
    }
}

extension EnvironmentValues {
    @Entry var conversationActions = ConversationActions()
}

extension SessionModel {
    /// The tool call an approval is about, to show its command or path.
    func toolCall(_ callId: String?) -> ToolCall? {
        guard let callId else { return nil }
        for block in live.reversed() { if case .tool(let call) = block, call.id == callId { return call } }
        for item in items.reversed() {
            guard case .assistant(_, let blocks, _, _) = item else { continue }
            for block in blocks.reversed() { if case .tool(let call) = block, call.id == callId { return call } }
        }
        return nil
    }

    /// A reasoning block's text as it stands now, so an open sheet follows the stream.
    func reasoningText(_ id: String) -> String? {
        for block in live { if case .reasoning(id, let text) = block { return text } }
        for item in items.reversed() {
            guard case .assistant(_, let blocks, _, _) = item else { continue }
            for block in blocks { if case .reasoning(id, let text) = block { return text } }
        }
        return nil
    }

    /// Whether this reasoning block is still growing: its last paragraph is not finished yet.
    func reasoningStreaming(_ id: String) -> Bool {
        if running, case .reasoning(id, _)? = live.last { return true }
        return false
    }
}

/// Its views in a row at their natural width when that fits, else one above the other, centred.
private struct RowOrColumn: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = measure(subviews, width: proposal.width)
        let gaps = spacing * CGFloat(max(0, sizes.items.count - 1))
        if sizes.row {
            return CGSize(width: sizes.items.map(\.width).reduce(0, +) + gaps, height: sizes.items.map(\.height).max() ?? 0)
        }
        return CGSize(width: sizes.items.map(\.width).max() ?? 0, height: sizes.items.map(\.height).reduce(0, +) + gaps)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = measure(subviews, width: bounds.width)
        for index in subviews.indices where !sizes.indices.contains(index) {
            subviews[index].place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .zero)
        }
        var x = bounds.minX, y = bounds.minY
        for (index, size) in zip(sizes.indices, sizes.items) {
            let origin = sizes.row
                ? CGPoint(x: x, y: bounds.midY - size.height / 2)
                : CGPoint(x: bounds.midX - size.width / 2, y: y)
            subviews[index].place(at: origin, proposal: ProposedViewSize(size))
            x += size.width + spacing
            y += size.height + spacing
        }
    }

    /// Views with nothing to show (a chip with no options yet) take no space and no gap.
    private func measure(_ subviews: Subviews, width: CGFloat?) -> (row: Bool, indices: [Int], items: [CGSize]) {
        let natural = subviews.map { $0.sizeThatFits(.unspecified) }
        let indices = natural.indices.filter { natural[$0].width > 0 }
        let rowWidth = indices.map { natural[$0].width }.reduce(0, +) + spacing * CGFloat(max(0, indices.count - 1))
        if rowWidth <= (width ?? .infinity) { return (true, indices, indices.map { natural[$0] }) }
        return (false, indices, indices.map { subviews[$0].sizeThatFits(ProposedViewSize(width: width, height: nil)) })
    }
}

/// Where a link in the conversation opens: the browser of the session it belongs to, found when
/// the link is tapped (`BrowserOwnership`). In a modifier of its own, as it reads the app.
private struct BrowserLinkScope: ViewModifier {
    @Environment(AppModel.self) private var app
    let sessionId: String
    let roomId: String?
    let beside: Bool

    func body(content: Content) -> some View {
        content.environment(\.browserLinks, BrowserLinks(sessionId: sessionId, origin: app.client.origin, beside: beside, roomId: roomId))
    }
}

/// The foot of the timeline: room for the floating chips, so they never sit on the last row. A view
/// of its own: whose browser a chip stands for is looked up in the session list, and read in the
/// conversation's body every change to that list would redraw the whole page.
private struct TimelineFoot: View {
    @Environment(AppModel.self) private var app
    let sessionId: String
    let roomId: String?
    let showsJobs: Bool
    let jobs: JobsModel
    let browserShown: Bool
    /// The conversation shows chips at all.
    let chips: Bool

    var body: some View {
        Color.clear.frame(height: chips ? max(1, ConversationActivity.room(sessionId: sessionId, roomId: roomId, showsJobs: showsJobs, jobs: jobs, browserShown: browserShown, in: app)) : 1)
    }
}

/// The conversation's name, for the app switcher. Read in a modifier of its own: where the name
/// comes from the session list, every change to that list would redraw the whole conversation.
private struct WindowTitle: ViewModifier {
    @Environment(AppModel.self) private var app
    let sessionId: String
    let hidden: Bool

    func body(content: Content) -> some View {
        content.navigationTitle(hidden ? "" : app.durableTitle(of: sessionId) ?? "")
    }
}

/// What the timeline brings that the conversation scrolls down for. A view of its own: read in the
/// conversation's body, the timeline, the messages on their way and the running state would each
/// redraw the whole page, bar and input included, at every change.
private struct TimelineFollow: View {
    let model: SessionModel
    /// The user's own message came in: the engine's copy, or one just sent, on screen before that.
    let ownMessage: () -> Void
    let turnStarted: () -> Void

    private var queued: [String] {
        model.composer.queueRows.map(\.id) + model.composer.steerRows.map(\.id) + model.composer.visiblePending.filter { $0.placement != .transcript }.map(\.id)
    }

    var body: some View {
        Color.clear
            .onChange(of: model.items.last?.id) { _, _ in
                if case .user? = model.items.last { ownMessage() }
            }
            .onChange(of: model.composer.bubbles.last?.id) { _, id in if id != nil { ownMessage() } }
            // A message queued or steered while the agent works shows at the foot: brought into view.
            .onChange(of: queued) { old, new in if !Set(new).subtracting(old).isEmpty { ownMessage() } }
            .onChange(of: model.running) { _, running in if running { turnStarted() } }
    }
}

/// Isolated observer for group relay row growth so `ConversationView` never redraws on relay ticks.
private struct GroupRelayFollow: View {
    @Environment(AppModel.self) private var app
    let onRelayRow: () -> Void

    var body: some View {
        Color.clear
            .onChange(of: app.botTeam.relayRowCount) { _, _ in onRelayRow() }
    }
}

/// Floating scroll-to-bottom and turn-jump buttons in their own view so flipping `scrollState.atBottom`
/// never re-evaluates `ConversationView` or its timeline.
private struct TimelineScrollButtons: View {
    let scrollState: TimelineScrollState
    let blank: Bool
    let canJumpTurns: Bool
    let openTurns: () -> Void
    let scrollToBottom: () -> Void

    var body: some View {
        let atBottom = scrollState.atBottom
        VStack(spacing: 8) {
            if !atBottom && !blank {
                VStack(spacing: 8) {
                    if canJumpTurns {
                        FloatingIcon(systemName: "list.bullet", label: "跳转到轮次", action: openTurns)
                    }
                    FloatingIcon(systemName: "chevron.down", label: "回到底部", action: scrollToBottom)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .padding(.trailing, 16)
        .padding(.bottom, 12)
        .animation(.snappy(duration: 0.18), value: atBottom)
    }
}

/// The timeline. Its own view so that projection and session-list updates, which
/// redraw `ConversationView`, do not re-diff every row.
private struct TimelineList: View {
    let model: SessionModel
    @Environment(AppModel.self) private var app
    @Environment(\.botTimeline) private var bot
    @Environment(\.botComposer) private var botChat

    var body: some View {
        // A Bot's chat leaves out the turns that answered another Bot (ds-bot draws none of them).
        let items = bot.map { bot in model.items.filter { !bot.hides($0) } } ?? model.items
        // A message just sent comes last, in the row its durable message takes over (`SessionModel.rowId`).
        let bubbles = model.composer.bubbles.map { TimelineItem.user(seq: .max, text: $0.text, attachments: $0.stored ?? [], requestId: $0.id) }
        let rows = (items + bubbles).enumerated().map { Row(id: model.rowId($0.element), index: $0.offset, item: $0.element) }
        let lastAssistant = items.last { if case .assistant = $0 { true } else { false } }?.id
        // The turn being worked on: the streamed attempt joins it, under one step line (as the web does).
        // A turn that has ended is not it: right after a send the session already runs while the new
        // message is still on its way, and the last reply would open up as if it were being written.
        let activeTurn: String? = if model.running, case .assistant(_, _, _, nil)? = items.last { items.last?.id } else { nil }
        // In a group, the user's message whose round a member refused is hidden (`FishPocketModeration`).
        let refusedInRoom = bot?.room == true ? Self.refusedMessages(in: items, relays: app.botTeam.moderatedRelays) : []
        // Not lazy: a lazy stack estimates the heights of rows it has not laid out, and when a long
        // timeline grows the estimate leaves the bottom-anchored viewport past the real end (a blank page
        // after sending). The snapshot holds only the recent history and rows skip unchanged redraws.
        VStack(alignment: .leading, spacing: 20) {
            if model.hasMoreHistory { LoadOlderTrigger(model: model) }
            // A Bot's chat moves to a fresh part when it grows long; the earlier parts come from ds-bot.
            if !model.hasMoreHistory, model.loaded, let from = bot?.earlierFrom { BotEarlierParts(sessionId: from) }
            ForEach(rows) { row in
                let item = row.item
                if bot?.room == true, case .assistant(_, let blocks, _, _) = item, let relay = RoomRelay(blocks: blocks) {
                    // A group round: its members' replies, under their names.
                    if !relay.empty { RoomRelayView(relay: relay, running: item.id == activeTurn).id(item.id) }
                } else if bot?.room == true, case .trigger(let trigger) = item, trigger.post {
                    // A Bot's post into the group: a message of the group, unless its round shows it already.
                    if !trigger.postShown { RoomPostView(trigger: trigger).id(item.id) }
                } else if refusedInRoom.contains(item.id) {
                    ModeratedNotice().id(row.id)
                } else if item.id == activeTurn, case .assistant(let turn, let blocks, let started, _) = item {
                    ActiveTurn(model: model, turn: turn, blocks: blocks, startedAt: started)
                } else {
                    let isLast = item.id == lastAssistant
                    TimelineRow(
                        item: item,
                        model: model,
                        isLast: isLast,
                        inProgress: false,
                        regenerationSource: isLast && botChat == nil && !model.deskPetWorking
                            ? RegenerationSource.resolve(replyIndex: row.index, in: items) : nil,
                        info: Self.turn(of: item).flatMap { model.turnInfo[$0] },
                        arrives: arrives(item)
                    )
                    .equatable()
                    .background(TimelineRowAnchor(id: row.id))
                    .id(row.id)
                }
            }
            // A message just sent comes first, then the lines saying the reply is on its way: until the
            // engine's copy of the message is in, they wait unseen. They hold their room from the send
            // on, so the message rises once, to where it stays: with the room made only as the turn
            // starts, the message settled and was then pushed up a second time.
            let sending = model.composer.pending.contains { $0.placement == .transcript }
            if (model.running || sending) && activeTurn == nil && bot?.room != true {
                LiveSection(model: model).modifier(Awaited(unseen: sending))
            }
            // A group round says who is speaking in its own place; a Bot's own chat shows the Bot at work.
            if (model.running || sending) && bot?.room != true {
                Group {
                    if case .bot(let id)? = botChat {
                        // Made again as it shows: its mark grows out of a point then, not while unseen.
                        if !hidesActivity(model, bot: bot) {
                            BotActivityLine(botId: id, model: model).id(sending)
                        }
                    } else {
                        RunningIndicator(since: model.runningSince)
                    }
                }
                .modifier(Awaited(unseen: sending))
            }
            // Messages waiting for the next turn, each with 「插话」: a view of its own, the queue being a projection.
            QueuedMessages(model: model)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 12)
        .readableWidth()
    }

    private struct Row: Identifiable {
        let id: String
        let index: Int
        let item: TimelineItem
    }

    /// The user's messages in a group whose round has a refused line.
    private static func refusedMessages(in items: [TimelineItem], relays: Set<String>) -> Set<String> {
        guard !relays.isEmpty else { return [] }
        var hidden: Set<String> = []
        for (index, item) in items.enumerated() where index + 1 < items.count {
            guard case .user = item, case .assistant(_, let blocks, _, _) = items[index + 1],
                  let relay = RoomRelay(blocks: blocks), relays.contains(relay.call.id) else { continue }
            hidden.insert(item.id)
        }
        return hidden
    }

    /// A message sent while the conversation is open rises into place; what a snapshot brought
    /// (opening it, a kept one catching up, a reconnect) is already there. The bubble of one just
    /// sent (`seq: .max`) always rises: a new conversation sent into at once (the chat mode's first
    /// message, a prompt it opens with) shows it before its first snapshot is in.
    private func arrives(_ item: TimelineItem) -> Bool {
        guard case .user(let seq, _, _, _) = item else { return false }
        if seq == .max { return true }
        return model.loaded && seq > model.snapshotThrough
    }

    private static func turn(of item: TimelineItem) -> Int? {
        if case .assistant(let turn, _, _, _) = item { return turn }
        return nil
    }

}

// Deliberately not a timeline row: the spinner is never a preservation anchor.
final class HistorySentinel: UIView {
    private weak var box: TimelineScroll.Box?
    private var observations: [NSKeyValueObservation] = []
    private(set) var page: SessionModel.OlderPage?

    func bind(to box: TimelineScroll.Box, page: SessionModel.OlderPage?) {
        if self.box !== box || box.sentinel !== self {
            detach()
            box.sentinel?.detach()
            self.box = box
            box.sentinel = self
            watchViewport()
        }
        self.page = page
        box.refreshHistoryOffer()
    }

    func detach() {
        observations.removeAll()
        page = nil
        if box?.sentinel === self {
            box?.sentinel = nil
            box?.refreshHistoryOffer()
        }
        box = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        watchViewport()
    }

    private func sampleViewport() { box?.refreshHistoryOffer() }

    override func layoutSubviews() {
        super.layoutSubviews()
        sampleViewport()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        sampleViewport()
    }

    // Just sample UIKit on movement. Only a change of eligibility or page
    // publishes an offer, never a per-pixel SwiftUI update or a polling loop.
    func watchViewport() {
        observations.removeAll()
        defer { box?.refreshHistoryOffer() }
        guard window != nil, let scroll = box?.scrollView else { return }
        let changed: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.sampleViewport() }
            } else {
                DispatchQueue.main.async { [weak self] in self?.sampleViewport() }
            }
        }
        observations = [
            scroll.observe(\.contentOffset) { _, _ in changed() },
            scroll.observe(\.bounds) { _, _ in changed() },
            scroll.observe(\.contentInset) { _, _ in changed() },
            scroll.observe(\.adjustedContentInset) { _, _ in changed() },
        ]
    }
}

private struct HistorySentinelView: UIViewRepresentable {
    let box: TimelineScroll.Box
    let page: SessionModel.OlderPage?

    func makeUIView(context: Context) -> HistorySentinel {
        let view = HistorySentinel()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: HistorySentinel, context: Context) {
        view.bind(to: box, page: page)
    }

    static func dismantleUIView(_ view: HistorySentinel, coordinator: ()) { view.detach() }
}

private struct LoadOlderTrigger: View {
    let model: SessionModel
    @Environment(\.timelineScroll) private var scroll

    var body: some View {
        let offer = scroll.box.historyOffer
        ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(HistorySentinelView(box: scroll.box, page: model.automaticHistoryPage))
            .task(id: offer) {
                guard let offer else { return }
                // The first layout has this in view until the bottom anchor takes hold.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                // Its own task: scrolling on must not cancel the request halfway.
                Task { @MainActor in
                    guard scroll.box.canLoadOlder(offer, in: model) else { return }
                    let box = scroll.box
                    await model.loadOlder(canPrepend: { box.canPrependHistory }, beforePrepending: {
                        guard box.scrollView?.window != nil else { return }
                        box.preservePosition()
                    })
                }
            }
            .accessibilityLabel("正在加载更早的消息")
    }
}

/// A line of the timeline that holds its place before it shows.
private struct Awaited: ViewModifier {
    let unseen: Bool

    func body(content: Content) -> some View {
        content
            .opacity(unseen ? 0 : 1)
            .animation(.easeOut(duration: 0.15), value: unseen)
            .accessibilityHidden(unseen)
    }
}

/// The turn being worked on, with the streamed attempt appended. Only this view
/// and `LiveSection` observe `live`, so a chunk does not redraw the rest of the timeline.
private struct ActiveTurn: View {
    let model: SessionModel
    let turn: Int
    let blocks: [AssistantBlock]
    let startedAt: Date?
    @Environment(\.botComposer) private var botChat
    @Environment(\.botTimeline) private var bot

    var body: some View {
        let live = shownLive(model, botChat: botChat, bot: bot, turn: turn)
        AssistantTurnView(blocks: blocks + live, turn: turn, inProgress: true, liveCount: live.count, startedAt: startedAt, endedAt: nil, info: model.turnInfo[turn])
    }
}

/// What of the streamed attempt shows. A Bot's own chat reads like a message from a person: its words
/// arrive whole, once written, and until then the Bot's line below says it is typing.
@MainActor
private func hidesActivity(_ model: SessionModel, bot: BotTimeline?) -> Bool {
    if let current = model.liveTurn, bot?.hiddenTurns.contains(current) == true { return true }
    guard let last = model.items.last else { return false }
    if case .trigger(let trigger) = last, trigger.handoff { return true }
    if case .assistant(let turn, _, _, _) = last, model.liveTurn == nil || model.liveTurn == turn {
        return bot?.hides(last) == true
    }
    return false
}

@MainActor
private func shownLive(_ model: SessionModel, botChat: BotComposer?, bot: BotTimeline?, turn: Int?) -> [AssistantBlock] {
    let live = model.live
    if let turn, let current = model.liveTurn, turn != current { return [] }
    guard case .bot? = botChat else { return live }
    if hidesActivity(model, bot: bot) { return [] }
    // Show only the opted-in thinking row. Draft text, tool arguments and
    // uncommitted cards stay out of the private conversation.
    guard bot?.showsThinking == true else { return [] }
    return live.filter { if case .reasoning = $0 { true } else { false } }
}

/// A running session before its turn has a durable message: the streamed attempt,
/// or just the step line (「正在分析请求」).
private struct LiveSection: View {
    let model: SessionModel
    @Environment(\.botComposer) private var botChat
    @Environment(\.botTimeline) private var bot

    var body: some View {
        let live = shownLive(model, botChat: botChat, bot: bot, turn: nil)
        // In a Bot's own chat the Bot's mark below is the loading line.
        if case .bot? = botChat, live.isEmpty {} else {
            AssistantTurnView(blocks: live, turn: nil, inProgress: true, liveCount: live.count, startedAt: nil, endedAt: nil)
        }
    }
}

/// Rows compare by value: rebuilding one with an unchanged item is skipped.
private struct TimelineRow: View, Equatable {
    @Environment(\.botTimeline) private var botTimeline
    let item: TimelineItem
    let model: SessionModel
    let isLast: Bool
    let inProgress: Bool
    let regenerationSource: RegenerationSource?
    let info: TurnInfo?
    var arrives = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item && lhs.model === rhs.model && lhs.isLast == rhs.isLast && lhs.inProgress == rhs.inProgress
            && lhs.regenerationSource == rhs.regenerationSource && lhs.info == rhs.info && lhs.arrives == rhs.arrives
    }

    var body: some View {
        switch item {
        case .user(_, let text, let attachments, let requestId):
            UserBubble(text: text, attachments: attachments, model: model, via: IMPlatform.via(requestId), arrives: arrives)
        case .assistant(let turn, let blocks, let started, let ended):
            AssistantTurnView(blocks: blocks, turn: turn, inProgress: inProgress, startedAt: started, endedAt: ended, regenerationSource: inProgress ? nil : regenerationSource, info: info)
        case .notice(let seq, let text, let isError):
            VStack(spacing: 10) {
                Label(text, systemImage: isError ? "exclamationmark.triangle" : "info.circle")
                    .font(.footnote)
                    .foregroundStyle(isError ? Palette.removed : Palette.secondary)
                // The web's send button turns into 继续生成 here; on a phone that button is the microphone.
                if isError, botTimeline?.ownsFailure != true, model.canContinue(after: seq) {
                    Button("继续生成") { Haptics.tap(); Task { await model.continueGeneration(after: seq) } }
                        .buttonStyle(.capsule(.outline, height: 44, fill: false))
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
        case .maxTokens:
            MaxTokensNotice(model: model)
        case .credential(_, let problem, let reason):
            CredentialNotice(id: item.id, problem: problem, reason: reason, model: model)
        case .quota(_, let text):
            QuotaNotice(id: item.id, text: text, model: model)
        case .questionReply(let reply):
            QuestionReplyBubble(reply: reply)
        case .trigger(let trigger):
            TriggerNotice(trigger: trigger)
        case .command(let command):
            CommandCard(command: command)
        case .compaction(let card):
            CompactionNotice(card: card)
        case .retry(let retry):
            RetryNotice(retry: retry)
        case .moderated:
            ModeratedNotice()
        }
    }
}

struct FloatingIcon: View {
    let systemName: String
    let label: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.ink)
                .frame(width: 40, height: 40)
                .background(Palette.background, in: Circle())
                .overlay(Circle().strokeBorder(Palette.stroke))
                .hitTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The turns of this session, newest last; tapping one scrolls to it (C-14).
private struct TurnJumpSheet: View {
    let outline: [TurnOutline]
    let jump: (TurnOutline) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // Newest first: the button shows while reading back, so the way home is on top.
            List(outline.sorted { $0.turn > $1.turn }) { entry in
                Button { jump(entry) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("第 \(entry.turn) 轮").font(.caption).foregroundStyle(Palette.secondary)
                        if !entry.prompt.isEmpty { Text(entry.prompt).font(.callout).foregroundStyle(Palette.ink).lineLimit(2) }
                        if !entry.response.isEmpty { Text(entry.response).font(.footnote).foregroundStyle(Palette.secondary).lineLimit(3) }
                    }
                }
                .groupedRow()
            }
            .groupedList()
            .navigationTitle("跳转到轮次")
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
    }
}

/// C-46. The official hint tells the user to send 「继续」; on a phone that is one button.
private struct MaxTokensNotice: View {
    let model: SessionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                StatusDot(state: .waiting)
                Text("已达到输出 token 上限").font(.subheadline.weight(.medium))
            }
            Text("回答被截断，已有输出保留在对话中。发送“继续”可让模型接着输出。")
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
            if !model.running {
                Button("继续") { Haptics.tap(); Task { await model.send(text: String(localized: "继续")) } }
                    .buttonStyle(.capsule(.outline, height: 44, fill: false))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UserBubble: View {
    let text: String
    let attachments: [Attachment]
    let model: SessionModel
    /// The chat app the message came in over (a Bot reached from one), by name.
    var via: String?
    /// Just sent: it rises from the composer into place.
    var arrives = false
    @State private var landed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false
    /// A long message (询问 AI writes one with an install log) folds to its first lines until asked for.
    @State private var open = false
    @State private var fullHeight: CGFloat = 0
    @State private var foldedHeight: CGFloat = 0
    @Environment(\.conversationActions) private var actions
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.userBubbleTint) private var bubbleTint

    private static let foldedLines = 8

    /// Short single-segment messages can never exceed `foldedLines` at non-accessibility sizes,
    /// so skip duplicate hidden measurement and geometry observers on ordinary chat bubbles.
    private var mightFold: Bool {
        if dynamicTypeSize.isAccessibilitySize || text.count > 48 || text.contains(">") { return true }
        var breaks = 0
        for scalar in text.unicodeScalars where scalar == "\n" || scalar == "\r" {
            breaks += 1
            if breaks >= Self.foldedLines - 1 { return true }
        }
        return false
    }

    var body: some View {
        let masked = SecretMask.masked(SessionMention.plain(text))
        let measureFold = mightFold
        let more = measureFold && fullHeight > foldedHeight + 1
        VStack(alignment: .trailing, spacing: 6) {
            ImageGroup(attachments: attachments.filter(\.isImage), alignment: .trailing)
            ForEach(Array(attachments.filter { !$0.isImage }.enumerated()), id: \.offset) { _, attachment in
                SentFileCard(attachment: attachment)
                    .frame(maxWidth: 280, alignment: .trailing)
            }
            if !text.isEmpty {
                let effectiveLimit = open || !measureFold ? nil : Self.foldedLines
                let userMenu = MessageMenuContext(
                    fullText: text,
                    allowSelectAll: masked == nil || revealed,
                    quote: (masked == nil || revealed) ? actions.quote : nil
                )
                Group {
                    if let masked, !revealed {
                        let uiColor = bubbleTint.map { UIColor($0.text) } ?? (UIColor(named: "Ink") ?? .label)
                        InlineSelectableTextView(
                            attributedText: SelectableMarkdownBuilder.plain(masked, monospaced: true, lineSpacing: 3, color: uiColor),
                            signature: "masked|\(masked.hashValue)|\(effectiveLimit ?? -1)|\(colorScheme == .dark)|\(dynamicTypeSize)|\(bubbleTint != nil)",
                            menuContext: userMenu,
                            expandToProposedWidth: false,
                            lineLimit: effectiveLimit,
                            selectionTint: uiColor
                        )
                    } else {
                        QuotedText(
                            text: text,
                            lineLimit: effectiveLimit,
                            selectable: true,
                            menuContext: userMenu
                        )
                    }
                }
                .modifier(UserBubbleFoldMeasure(active: measureFold, open: open, text: text, foldedHeight: $foldedHeight, fullHeight: $fullHeight))
                .font(.body)
                .lineSpacing(3)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .userBubble()
                if open || more {
                    Button { withAnimation(.snappy) { open.toggle() } } label: {
                        Text(open ? "收起" : "全文").font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink).padding(.trailing, 6)
                    }
                    .buttonStyle(.plain)
                }
                if masked != nil {
                    Button { revealed.toggle() } label: {
                        Image(systemName: revealed ? "eye.slash" : "eye").font(.caption).foregroundStyle(Palette.secondary).hitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(revealed ? "隐藏密钥" : "显示密钥")
                }
            }
            if let via {
                Label("来自\(via)", systemImage: "arrow.down.left.circle").font(.caption2).foregroundStyle(Palette.faint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 60)
        // Seen from its first frame, at the foot of its rise: the message is on screen in the pass
        // that empties the input. Faded in, it was nowhere for the first frames after the tap.
        .scaleEffect(arrives && !landed && !reduceMotion ? 0.9 : 1, anchor: .bottomTrailing)
        .offset(y: arrives && !landed && !reduceMotion ? 36 : 0)
        // By `arrives`: turned on after the bubble showed, a plain `.task` never ran again and left it
        // at the foot of its rise, over the reply below.
        .task(id: arrives) {
            guard arrives, !landed else { return }
            // After the pass that laid the new row out: started inside it, the first of the rise is over before a frame is drawn.
            await Task.yield()
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { landed = true }
        }
    }
}

private struct UserBubbleFoldMeasure: ViewModifier {
    let active: Bool
    let open: Bool
    let text: String
    @Binding var foldedHeight: CGFloat
    @Binding var fullHeight: CGFloat

    func body(content: Content) -> some View {
        if active {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !open { foldedHeight = $0 } }
                .background(alignment: .topLeading) {
                    QuotedText(text: text)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                }
        } else {
            content
        }
    }
}

/// One assistant turn. Its work (reasoning and tool calls) sits under one grey line
/// above the answer: what it is doing while it runs (open), and once done its title
/// with 「已完成，用时…」 (folded, unless it failed, was stopped or was steered: C-32). A Bot's
/// finished reply has no such line, and what a Bot said is never folded into it.
/// A finished turn adds its plan and file cards; its actions are a long press away (`TurnMenu`).
struct AssistantTurnView: View {
    let blocks: [AssistantBlock]
    /// nil for the streamed attempt, which has no turn yet.
    let turn: Int?
    let inProgress: Bool
    /// The trailing blocks still being streamed.
    var liveCount = 0
    let startedAt: Date?
    let endedAt: Date?
    var regenerationSource: RegenerationSource?
    var info: TurnInfo?
    /// nil until the reader taps the line; then their choice holds for this turn.
    @State private var choice: Bool?
    @State private var landed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.conversationActions) private var actions
    @Environment(AppModel.self) private var app
    /// A Bot's chat: its reasoning shows only when asked for, and what it did beyond its words is drawn.
    @Environment(\.botTimeline) private var bot
    /// A Bot's own chat: the Bot's mark at the tail is the one loading indicator.
    @Environment(\.botComposer) private var botChat
    private var hasTools: Bool { bot?.room != true }
    @Environment(\.fileLinkScope) private var linkScope

    private func layoutScope(_ block: AssistantBlock) -> String? {
        guard bot?.room != true, let linkScope, !linkScope.isRemote else { return nil }
        // Length-prefix the arbitrary session/block IDs; turn numbers may be reused in a different session.
        return "\(linkScope.sessionId.utf8.count):\(linkScope.sessionId):\(turn ?? -1):\(block.id.utf8.count):\(block.id)"
    }

    private var cardWitness: FishCardWitness? {
        guard app.cardClock.enabled, let turn, case .bot? = botChat, let bot, !bot.room,
              let linkScope, !linkScope.isRemote, bot.sessionId == linkScope.sessionId else { return nil }
        return app.cardClock.witness(session: bot.sessionId, turn: turn)
    }

    private var stayOpen: Bool {
        inProgress || info?.steered == true || ["aborted", "interrupted", "error"].contains(info?.closedKind ?? "")
    }

    var body: some View {
        let finalStart = finalAnswerStart
        let finished = !inProgress && endedAt != nil
        let layoutComplete = finished && info?.inlineLayoutComplete == true
        let layoutSummaryOnly = finished && !layoutComplete
        let showWork = choice ?? stayOpen
        let ownChat = if case .bot? = botChat { true } else { false }
        // Hold drafts until the Bot finishes. A card waiting for input still gets
        // its introduction, and a published display-only view need not wait for prose.
        let quiet = inProgress && ownChat
        // A Bot's reply held back while it was written comes in as a whole: it fades and rises into
        // place. Decided from when the turn ended, so the first pass that shows it already knows.
        let arrives = ownChat && finished && endedAt.map { -$0.timeIntervalSinceNow < 3 } == true
        let tailShown = !quiet || blocks.dropFirst(finalStart).contains { block in
            if case .tool(let call) = block { BotTurnEvents.cards.contains(call.displayName) } else { false }
        }
        let visibleStart = tailShown ? finalStart : blocks.count
        // Keep one presenter as a view moves between the tail and earlier steps.
        // Never promote a streamed call, a draft, or content from another session.
        let published: [AssistantBlock] = if quiet, let bot, !bot.room, let linkScope,
                                            !linkScope.isRemote, bot.sessionId == linkScope.sessionId {
            BotTurnEvents.publishedViews(in: blocks.dropLast(liveCount).prefix(visibleStart))
        } else { [] }
        // With nothing of the turn to show (a Bot at work in its own chat) there is no view at all. An
        // empty stack would still be a row of the timeline: the spacing around it pushed the message
        // above it up a little as the turn's first step came in.
        // A Bot's finished reply has no step line, as in ds-bot's own window: what it did that a reader
        // wants is drawn in the reply (`BotTurnEvents`), and opened, the line held little else.
        // A reply cut short keeps it, for the 「已停止」「处理失败」 it carries.
        let botReply = bot != nil && !inProgress && !["aborted", "interrupted", "error"].contains(info?.closedKind ?? "")
        // Everything a Bot said is its reply, as ds-bot draws each step's words: what it said before
        // a tool call too, in order with what it did between, and never only inside the step line.
        // A group's own turns are left as they are: its members' replies are drawn from its rounds.
        let botWords = bot != nil && bot?.room != true && !inProgress
        // What native commands did (`DeviceCards`): under their call while the work shows, else on
        // their own like the pictures, or in order with a Bot's words. None in a group chat.
        let cardsInline = !botReply && !quiet && showWork
        let cardsApart = bot?.room != true && !cardsInline && !quiet
        let thoughts = (botReply || quiet) && bot?.showsThinking == true
            ? blocks.prefix(finalStart).enumerated().filter { if case .reasoning = $0.element { true } else { false } }
            : []
        let explainLimit = if ownChat, let bot, !bot.room, let linkScope,
                              !linkScope.isRemote, bot.sessionId == linkScope.sessionId {
            BotTurnEvents.shouldExplainLimit(in: blocks.dropLast(liveCount))
        } else { false }
        if tailShown || !published.isEmpty || !thoughts.isEmpty || explainLimit {
            VStack(alignment: .leading, spacing: 8) {
                if explainLimit {
                    Label("这张卡片当时超过了旧版的大小限制，未能显示。", systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !thoughts.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(thoughts, id: \.element.id) { index, block in
                            BlockView(block: block, live: isLive(index)).equatable()
                        }
                        if let turn, finished { BotThinkingTime(turn: turn) }
                    }
                }
                // While working the step line always shows (the one loading indicator of the turn);
                // a streamed answer with no work before it needs none.
                if !botReply, !quiet, finalStart > 0 || (inProgress && !ownChat && (blocks.isEmpty || liveCount == 0)) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { choice = !showWork }
                    } label: {
                        HStack(spacing: 6) {
                            if inProgress && !ownChat { ProgressView().controlSize(.mini) }
                            Text(summaryLine).lineLimit(1).truncationMode(.middle)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Palette.faint)
                                .rotationEffect(.degrees(showWork ? 90 : 0))
                        }
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondary)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(showWork ? "收起步骤" : "展开步骤")
                    if showWork, finalStart > 0 {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(blocks.prefix(finalStart).enumerated()), id: \.element.id) { index, block in
                                if bot?.hides(block) != true, !(botWords && Self.isText(block)) {
                                    BlockView(block: block, live: isLive(index), deviceCards: bot?.room != true,
                                              intelligentScope: layoutScope(block), persistIntelligentState: layoutComplete,
                                              summarizeIntelligentLayout: layoutSummaryOnly).equatable()
                                }
                            }
                            if let bot, bot.showsThinking, let turn, finished { BotThinkingTime(turn: turn) }
                        }
                        .padding(.leading, 12)
                        .overlay(alignment: .leading) { Rectangle().fill(Palette.stroke).frame(width: 2) }
                    }
                }
                // Pictures the turn made are what it was for: they stay out when its work folds away.
                if hasTools, !botReply, !quiet, !showWork {
                    ForEach(madePictures, id: \.id) { call in ImageGenCard(call: call, live: false) }
                }
                if cardsApart, !botWords {
                    ForEach(deviceCalls, id: \.id) { call in DeviceCards(call: call) }
                }
                // In a Bot's chat: what it did while working, above its words; a card it ended on, below them.
                if bot != nil && !quiet && !botWords, BotTurnEvents.hasDrawnTools(in: blocks.prefix(finalStart)) { BotTurnEvents(blocks: Array(blocks.prefix(finalStart))) }
                if tailShown || !published.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        if botWords {
                            // Its words before the last ones, each step's followed by what it did, and the
                            // pictures a finished reply made where it made them. They arrive with the rest.
                            let pictures: Set<String> = botReply ? Set(madePictures.map(\.id)) : []
                            ForEach(Array(blocks.prefix(finalStart)), id: \.id) { block in
                                switch block {
                                case .text: BlockView(block: block, live: false, intelligentScope: layoutScope(block), persistIntelligentState: layoutComplete,
                                                      summarizeIntelligentLayout: layoutSummaryOnly).equatable()
                                case .tool(let call) where pictures.contains(call.id): ImageGenCard(call: call, live: false)
                                case .tool(let call):
                                    BotTurnEvents(blocks: [block])
                                    if cardsApart, !call.device.isEmpty { DeviceCards(call: call) }
                                default: EmptyView()
                                }
                            }
                        }
                        ForEach(Array(blocks.enumerated().dropFirst(visibleStart)), id: \.element.id) { index, block in
                            if case .tool(let call) = block {
                                if VoiceMessageBubble.handles(call) { VoiceMessageBubble(call: call, live: isLive(index)) }
                            } else {
                                BlockView(block: block, live: isLive(index), closing: finished, intelligentScope: layoutScope(block), persistIntelligentState: layoutComplete,
                                                      summarizeIntelligentLayout: layoutSummaryOnly).equatable()
                                    .environment(\.fileMentions, finished ? mentions : [:])
                            }
                        }
                        if hasTools, bot != nil, !published.isEmpty || BotTurnEvents.hasDrawnTools(in: blocks.dropFirst(visibleStart)) {
                            BotTurnEvents(blocks: published + Array(blocks.dropFirst(visibleStart)))
                        }
                    }
                    .opacity(arrives && !landed ? 0 : 1)
                    .offset(y: arrives && !landed && !reduceMotion ? 10 : 0)
                    .task(id: arrives) {
                        guard arrives, !landed else { return }
                        // As the user's own bubble does: after the pass that laid the row out, and with
                        // what the turn's end brings held back until the reply is in place.
                        app.replyArrives()
                        await Task.yield()
                        withAnimation(.smooth(duration: 0.3)) { landed = true }
                    }
                }
                if finished {
                    if hasTools {
                        ForEach(plans, id: \.plan) { plan in PlanCard(title: plan.title, plan: plan.plan) }
                    }
                    if let files = info?.deliverables, !files.isEmpty { DeliverableCards(files: files) }
                    if hasTools {
                        let changes = FileChange.collect(blocks)
                        if !changes.isEmpty { ChangeCapsule(changes: changes, open: actions.openChanges) }
                    }
                    if let turn, let session = bot?.sessionId ?? linkScope?.sessionId {
                        PhoneRecordingCards(session: session, turn: turn)
                    }
                }
            }
            .environment(\.messageMenuContext, turnMenuContext(finished: finished))
            .environment(\.fishCardWitness, cardWitness)
            .environment(\.hiddenDeviceCards, deviceCalls.isEmpty ? [] : DeviceCards.hidden(in: deviceCalls))
        }
    }

    /// The calls of the work that ran native commands with something to show.
    private var deviceCalls: [ToolCall] {
        blocks.prefix(finalAnswerStart).compactMap { block in
            if case .tool(let call) = block, !call.device.isEmpty { return call }
            return nil
        }
    }

    private static let cutShortKinds: Set<String> = ["aborted", "interrupted", "error"]

    static func readableMenuText(_ closing: String) -> String {
        // JSON escapes can conceal credentials until the fallback is decoded.
        MarkdownBlock.replacingIntelligentLayouts(in: closing) { SecretMask.masked($0) ?? $0 }
    }

    private func turnMenuContext(finished: Bool) -> MessageMenuContext {
        guard finished else { return MessageMenuContext() }
        let closing = info?.closingText.isEmpty == false ? (info?.closingText ?? "") : answerText
        let usage = info?.usageBroken == true ? nil : info?.usage
        let regenAction: (() -> Void)? = if botChat == nil, let source = regenerationSource {
            { actions.regenerate(source) }
        } else { nil }
        let shareImageAction: (() -> Void)? = if botChat == nil, let turn, let share = actions.shareImage {
            { share(.assistant(turn: turn, blocks: blocks, startedAt: startedAt, endedAt: endedAt)) }
        } else { nil }
        let forkAction: (() -> Void)? = if botChat == nil, let turn {
            { actions.fork(turn) }
        } else { nil }
        let readable = Self.readableMenuText(closing)
        return MessageMenuContext(
            fullText: readable,
            allowSelectAll: true,
            quote: (!readable.isEmpty && !Self.cutShortKinds.contains(info?.closedKind ?? "")) ? actions.quote : nil,
            regenerate: regenAction,
            shareText: (botChat != nil && !readable.isEmpty) ? readable : nil,
            saveMarkdown: (botChat != nil && !closing.isEmpty) ? .init(name: String(readable.prefix(24)), text: closing) : nil,
            shareImage: shareImageAction,
            fork: forkAction,
            openBotDM: nil,
            usage: usage.map { u in
                .init(
                    timeLabel: info?.closingTime.map { TimelineFormat.clock($0) } ?? "",
                    label: String(localized: "用量 \(TimelineFormat.compact(u.total))"),
                    open: { actions.present(.usage(u)) }
                )
            }
        )
    }

    private var mentions: [String: String] {
        FileMentions.make((info?.producedPaths ?? []) + (info?.deliverables.map(\.path) ?? []))
    }

    private var answerText: String {
        blocks.compactMap { if case .text(_, let text) = $0 { return text }; return nil }.joined()
    }

    /// The image tool calls of the folded work: those that made pictures, or the last failure
    /// when none did (with its way to the settings).
    private var madePictures: [ToolCall] {
        let calls = blocks.prefix(finalAnswerStart).compactMap { block -> ToolCall? in
            if case .tool(let call) = block, ImageGenCard.handles(call), call.finished { return call }
            return nil
        }
        let made = calls.filter { !$0.isError }
        if !made.isEmpty { return made }
        return calls.last.map { [$0] } ?? []
    }

    private var plans: [(title: String, plan: String)] {
        blocks.compactMap { block in
            guard case .tool(let call) = block, call.displayName == "exit_plan_mode",
                  let plan = call.arguments["plan"].string, let title = PlanCard.title(of: plan) else { return nil }
            return (title, plan)
        }
    }

    /// Index of the trailing run of text blocks (the answer after the last tool call). A voice
    /// message is an answer too: it ends the turn, and it stays out when the work folds away.
    private var finalAnswerStart: Int {
        var index = blocks.count
        // A Bot often says something and then ends its turn on a card (a question, a view, a
        // request): those words are its reply, not narration of work, so the card counts as the tail.
        if bot != nil {
            while index > 0 {
                if case .text = blocks[index - 1] { index -= 1; continue }
                if case .tool(let call) = blocks[index - 1],
                   BotTurnEvents.cards.contains(call.displayName) || VoiceMessageBubble.handles(call) { index -= 1; continue }
                break
            }
            // Only cards and no words: nothing to lift out of the steps.
            if !blocks[index...].contains(where: Self.isAnswer) { index = blocks.count }
            return index
        }
        while index > 0, Self.isAnswer(blocks[index - 1]) { index -= 1 }
        return index
    }

    private static func isText(_ block: AssistantBlock) -> Bool {
        if case .text = block { true } else { false }
    }

    /// Words of the reply: text, or a voice message.
    private static func isAnswer(_ block: AssistantBlock) -> Bool {
        switch block {
        case .text: true
        case .tool(let call): VoiceMessageBubble.handles(call)
        default: false
        }
    }

    private func isLive(_ index: Int) -> Bool { inProgress && index >= blocks.count - liveCount }

    private var calls: [ToolCall] {
        blocks.compactMap { if case .tool(let call) = $0 { return call }; return nil }
    }

    private var summaryLine: String {
        if inProgress {
            // As the web: the running tool, else the reasoning streaming, else the model is on its next step.
            if case .tool(let call)? = blocks.prefix(finalAnswerStart).last, !call.finished {
                let kind = StepKind(tool: call.name)
                let streaming = isLive(finalAnswerStart - 1)
                return [streaming ? kind.preparing : kind.running, call.summary].filter { !$0.isEmpty }.joined(separator: " · ")
            }
            if case .reasoning(_, let text)? = blocks.last, liveCount > 0 {
                let summary = ReasoningSummary.make(text, live: true)
                if !summary.isEmpty { return summary }
            }
            return StepKind.thinking.running
        }
        // A voice message is the reply, not a step of the work.
        return [StepKind.title(calls: calls.filter { !VoiceMessageBubble.handles($0) }), closedLabel].compactMap { $0 }.joined(separator: " · ")
    }

    private var closedLabel: String? {
        switch info?.closedKind {
        case "aborted", "interrupted": return String(localized: "已停止")
        case "error": return String(localized: "处理失败")
        default:
            guard let endedAt, let start = info?.startedAt ?? startedAt else { return endedAt == nil ? nil : String(localized: "已完成") }
            let seconds = Int(endedAt.timeIntervalSince(start).rounded())
            return seconds >= 1 ? String(localized: "已完成，用时 ") + TimelineFormat.duration(seconds) : String(localized: "已完成")
        }
    }
}

/// 「深度求索中，用时 12秒 ···」 at the tail of a running turn (C-16).
private struct RunningIndicator: View {
    let since: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Group {
                if let since {
                    Text("深度求索中，用时 \(TimelineFormat.duration(max(1, Int(context.date.timeIntervalSince(since))))) ···")
                } else {
                    Text("深度求索中")
                }
            }
            .font(.footnote)
            .foregroundStyle(Palette.secondary)
            .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 「改动了 N 个文件 +a −b」: opens the workbench on 改动. A line like the work above it, not a button to reckon with.
private struct ChangeCapsule: View {
    let changes: [FileChange]
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            WorkRowLabel(
                systemImage: "doc",
                text: String(localized: "改动了 \(changes.count) 个文件") + " +\(changes.reduce(0) { $0 + $1.added }) −\(changes.reduce(0) { $0 + $1.removed })"
            )
        }
        .buttonStyle(.plain)
    }
}

private struct BlockView: View, Equatable {
    let block: AssistantBlock
    let live: Bool
    /// In the closing message of a finished turn, which links file names (C-24).
    var closing = false
    /// What native commands did shows under their call (`DeviceCards`); not in a group chat.
    var deviceCards = true
    var intelligentScope: String? = nil
    var persistIntelligentState = false
    var summarizeIntelligentLayout = false

    var body: some View {
        switch block {
        case .reasoning(let id, let text):
            ReasoningView(id: id, text: text, live: live)
        case .text(_, let text):
            MarkdownView(text: text, cached: !live, linksFiles: closing, selectable: !live,
                         intelligentScope: intelligentScope, persistIntelligentState: persistIntelligentState,
                         intelligentSummaries: intelligentScope != nil && summarizeIntelligentLayout)
        case .tool(let call):
            if ImageGenCard.handles(call) {
                VStack(alignment: .leading, spacing: 4) {
                    ToolCallView(call: call, live: live)
                    ImageGenCard(call: call, live: live)
                }
            } else if deviceCards, !call.device.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ToolCallView(call: call, live: live)
                    DeviceCards(call: call).padding(.bottom, 6)
                }
            } else {
                ToolCallView(call: call, live: live)
            }
        case .image(_, let attachment):
            ImageGroup(attachments: [attachment])
        }
    }
}

/// The reasoning's first line as a row, the same as a tool call's (C-25); the whole of it in a sheet.
private struct ReasoningView: View {
    let id: String
    let text: String
    let live: Bool
    @Environment(\.conversationActions) private var actions

    var body: some View {
        let summary = ReasoningSummary.make(text, live: live)
        Button {
            actions.present(.reasoning(id: id, text: text))
        } label: {
            WorkRowLabel(systemImage: "lightbulb", text: summary.isEmpty ? String(localized: "思考") : summary)
        }
        .buttonStyle(.plain)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contextMenu {
            Button { copyToPasteboard(text) } label: { Label("复制", systemImage: "doc.on.doc") }
            // Finished reasoning only: text still streaming is not settled enough to quote.
            if !live, let quote = actions.quote {
                Button { quote(text) } label: { Label("引用", systemImage: "quote.opening") }
            }
        }
        .accessibilityLabel(Text("思考：\(summary)"))
    }
}

/// A reasoning block in full; it keeps growing while the model thinks.
struct ReasoningSheet: View {
    let id: String
    let text: String
    var model: SessionModel?
    /// The text as it stands now, where no session model holds it (a remote session).
    var current: ((String) -> String?)?
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    /// The 思考过程翻译 plugin's view of this block; only for this phone's sessions.
    @State private var translation: ReasoningTranslation?
    @State private var original = false

    private var latest: String { model?.reasoningText(id) ?? current?(id) ?? text }

    var body: some View {
        let text = latest
        let translated = translation?.setup == nil ? nil : translation
        let shown = translated.map { original || $0.failed ? text : $0.text } ?? text
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let translated { ReasoningTranslationBar(translation: translated, original: $original) }
                    MarkdownView(text: shown, cached: false).modifier(LinkOpening())
                }
                .padding(16)
            }
            .background(Palette.background)
            .navigationTitle("思考")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { copyToPasteboard(shown) } label: { Image(systemName: "doc.on.doc") }
                        .accessibilityLabel("复制")
                }
            }
            .closeButton(dismiss)
        }
        .detailSheet()
        .task {
            guard let model else { return }
            let translation = ReasoningTranslation(sessionId: model.sessionId, client: app.client)
            self.translation = translation
            translation.update(latest, running: model.reasoningStreaming(id))
            await translation.prepare()
        }
        .onChange(of: text) { translation?.update(text, running: model?.reasoningStreaming(id) ?? false) }
        .onChange(of: model?.reasoningStreaming(id)) { _, streaming in translation?.update(latest, running: streaming ?? false) }
        .onDisappear { translation?.cancel() }
    }
}

/// 「允许运行这条命令？」: the command in full above the two answers, which stay under the
/// thumb. Pulling it down keeps it waiting behind the 「等你允许」 line; the conversation stays
/// usable behind it, to check what led here before answering.
struct ApprovalSheet: View {
    let approval: PendingApproval
    let call: ToolCall?
    /// Where this one stands among those waiting; nil when it is alone.
    var position: (current: Int, total: Int)?
    let answer: (Bool) -> Void

    var body: some View {
        PinnedActionsSheet {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if let position {
                        Text(verbatim: "\(position.current)/\(position.total)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Palette.secondary)
                            .accessibilityLabel(Text("第 \(position.current) 个，共 \(position.total) 个"))
                    }
                }
                ApprovalReasonText(text: ApprovalReasonText.plain(approval.reason) ?? String(localized: "\(ToolStyle.name(of: tool)) 需要你确认后才会执行。"))
                if let detail, !detail.isEmpty { CommandBlock(text: detail) }
            }
            .padding(EdgeInsets(top: 28, leading: 22, bottom: 8, trailing: 22))
        } actions: {
            HStack(spacing: 10) {
                Button("拒绝") { Haptics.tap(); answer(false) }.buttonStyle(.capsule(.secondary))
                Button("允许") { Haptics.success(); answer(true) }.buttonStyle(.capsule())
            }
            .padding(EdgeInsets(top: 10, leading: 22, bottom: 22, trailing: 22))
        }
    }

    private var tool: ToolCall { call ?? ToolCall(id: "", name: approval.toolName, arguments: .null, rawArguments: "") }

    private var title: String {
        switch tool.displayName {
        case "bash", "pwsh", "terminal": String(localized: "允许运行这条命令？")
        case "edit", "str_replace", "str_replace_editor", "multi_edit", "write", "write_file", "create", "apply_patch": String(localized: "允许修改这个文件？")
        case "web_fetch", "fetch": String(localized: "允许访问这个网页？")
        default: String(localized: "允许使用「\(ToolStyle.name(of: tool))」？")
        }
    }

    private var detail: String? {
        guard let call else { return nil }
        return call.arguments["command"].string ?? call.summary
    }
}

/// The reason an approval gives, two lines of it until tapped: it is the model's own prose.
private struct ApprovalReasonText: View {
    let text: String
    @State private var open = false
    @State private var fullHeight: CGFloat = 0
    @State private var clippedHeight: CGFloat = 0

    /// The mode names the engine and the model write, in the words the permission menu uses.
    static func plain(_ reason: String?) -> String? {
        guard var text = reason, !text.isEmpty else { return nil }
        let names = [
            "danger-full-access": String(localized: "完全权限"),
            "workspace-write": String(localized: "工作区内修改"),
            "read-only": String(localized: "仅可查看"),
        ]
        for (mode, name) in names {
            let quoted = String(localized: "「\(name)」")
            // 「使用 danger-full-access 权限」: the name already says 权限.
            text = text.replacingOccurrences(of: "\(mode) 权限", with: quoted)
            text = text.replacingOccurrences(of: "(?<![\\w-])\(mode)(?![\\w-])", with: quoted, options: .regularExpression)
        }
        return text
    }

    var body: some View {
        let more = fullHeight > clippedHeight + 1
        Button {
            guard open || more else { return }
            withAnimation(.snappy) { open.toggle() }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .lineLimit(open ? nil : 2)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !open { clippedHeight = $0 } }
                    .background(alignment: .topLeading) {
                        Text(text)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                    }
                if open || more {
                    Text(open ? "收起" : "全文").font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink)
                }
            }
            .font(.subheadline)
            .foregroundStyle(Palette.secondary)
            .lineSpacing(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// What is being approved, every character of it: lines wrap, and a long one scrolls in its
/// own block with a note that it does, so nothing is agreed to unseen.
private struct CommandBlock: View {
    let text: String
    @State private var height: CGFloat = 52
    private let limit: CGFloat = 220

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                Text(text)
                    .font(.subheadline.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { LayoutLoopGuard.tick("CommandBlock.height"); height = $0 }
            }
            .frame(height: min(height, limit))
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            .background(Palette.field, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if height > limit {
                Text("内容较长，滑动查看全部").font(.caption).foregroundStyle(Palette.secondary)
            }
        }
    }
}

/// What a conversation in the split view's detail can do with the sidebar. Equal while the same
/// actions are there: a closure is new on every pass of the view that sets it, and an environment
/// value that changes each time redraws everything under it.
struct SplitSidebar: Equatable {
    /// The list makes way for the workbench beside the conversation (`WorkbenchRoom.Fit.listAway`).
    var makeRoom: () -> Void = {}
    /// The workbench no longer needs the list's room: a list that made way for it comes back.
    var giveRoomBack: () -> Void = {}
    /// Shows or hides the sidebar, where the bar needs a button for it (nil where the system's is there).
    var toggle: (() -> Void)?
    /// Goes up each time the user brings the list back where the workbench beside needs its room:
    /// the workbench closes.
    var listBack = 0
    /// Goes up each time the system brought the list back as the window was resized, once the
    /// split view has its new width (`MainView.listMoved`).
    var resized = 0
    /// Where the workbench goes as this split view's width stands. Outside a split view, beside
    /// the conversation wherever the width is regular.
    var fit = WorkbenchRoom.Fit.besideList

    /// As either changes, the conversation on screen puts its rule to the split view again.
    var roomCheck: RoomCheck { RoomCheck(fit: fit, resized: resized) }

    struct RoomCheck: Equatable {
        let fit: WorkbenchRoom.Fit
        let resized: Int
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.toggle == nil) == (rhs.toggle == nil) && lhs.listBack == rhs.listBack && lhs.resized == rhs.resized && lhs.fit == rhs.fit
    }
}

/// The room for the workbench beside a conversation in a split view: one rule for the 会话 tab,
/// the Bot tab and the split view of an iPad before iOS 18, worked out from what the split view
/// itself is given and its list takes, not from the window. The window's width says nothing of the
/// tab bar's sidebar, a column of its own from iPadOS 26 on in landscape (iPad Pro 11, landscape:
/// 1210 pt, of which the conversation and the workbench had 610 beside the list, and iOS 26's
/// inspector, with no room, was laid over the conversation, dimmed), nor of a window narrowed by
/// Stage Manager or Split View.
///
/// The workbench is beside the conversation as long as the conversation is left `conversation`
/// beside it: with the list where the split view has room for the list too, with the list away
/// (it comes back once the workbench closes, or the room is there again) where it has not. Where
/// even that is too little, the workbench is the conversation's sheet, as in a compact width.
struct WorkbenchRoom: Equatable {
    /// The workbench beside the conversation: the column's width, and the inspector's as it opens.
    static let workbench: CGFloat = 420
    /// The least the conversation is left beside it: the narrow column of an iPad's Split View.
    /// Short of room, iOS 26's inspector narrows to its least (320) and keeps beside a conversation
    /// of 392 (iPad Pro 13, upright, the list there), but lies over one of 290 (iPad Pro 11 on
    /// iPadOS 27, landscape, the tab bar's sidebar and the list there): with 420 + 320 it never
    /// comes near that, and the column before iOS 26 leaves the conversation 320 at the least.
    static let conversation: CGFloat = 320

    enum Fit: Equatable {
        /// The conversation and the workbench both fit beside the list.
        case besideList
        /// They fit once the list is away.
        case listAway
        /// No room beside the conversation: the workbench is its sheet.
        case sheet
    }

    /// The split view's width: the tab's page (without the tab bar's sidebar where it is a column),
    /// the window's where there is no tab bar. 0 until it is measured.
    var split: CGFloat = 0
    /// The list's column, as it was last seen; its ideal width before then.
    var list: CGFloat = 320

    var fit: Fit {
        let needed = Self.workbench + Self.conversation
        if split == 0 || split - list >= needed { return .besideList }
        return split >= needed ? .listAway : .sheet
    }
}

/// The workbench beside the conversation. From iPadOS 26 on, an inspector. Before that an inspector
/// on an upright iPad is laid over the conversation, dimmed under it, so there it is a column of its own.
///
/// Given the conversation's state and not a page built by it: built there, the page (its
/// closures) was a new one on every pass of the conversation's body, and the inspector was set
/// again each time. On iPadOS 26 that makes a sheet up from the list beside the conversation
/// over again, as a focused value that changes does before it (`WorkbenchCommands.Box`).
private struct WorkbenchBeside: ViewModifier {
    let model: SessionModel
    @Binding var open: Bool
    @Binding var tab: WorkbenchTab
    /// There is room for it beside the conversation; where there is not, it is the conversation's sheet.
    let regular: Bool
    /// iOS 26's inspector, unless the page is pushed where one breaks the push (`workbenchInSheet`).
    /// Never on iPhone Duo: turned while open, an inspector the system lays out again in the
    /// rotation (a tab out of sight held one, even closed) crashed the app (`UISplitViewController
    /// internal inconsistency: unexpected column dimension for resizing`), as it did on a big
    /// iPhone turned upright before the iPhone was held upright only. The column of its own works there.
    var inspector = true

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), inspector {
            content.inspector(isPresented: Binding(get: { regular && open }, set: { if !$0 { open = false } })) {
                // Only where it is shown: on a phone this content stays built while closed, and its
                // toolbar lands in the conversation's bar.
                if regular { page.inspectorColumnWidth(min: 320, ideal: WorkbenchRoom.workbench, max: 640) }
            }
        } else {
            HStack(spacing: 0) {
                content
                if open && regular {
                    HStack(spacing: 0) {
                        Divider()
                        page.frame(width: WorkbenchRoom.workbench)
                    }
                    .transition(.move(edge: .trailing))
                }
            }
            .animation(.snappy(duration: 0.3), value: open && regular)
            .modifier(BarOverWorkbench(beside: open && regular))
        }
    }

    private var page: some View {
        WorkbenchView(model: model, tab: $tab, beside: true) { open = false }
    }
}

/// Before iOS 26 the conversation's bar takes the page colour once the messages run under it
/// (`conversationBar`). The bar spans the workbench beside the conversation too, and then went by
/// the workbench's list, at its top, and stayed see-through: the messages ran on under the status
/// bar and the floating tab bar (seen on iPadOS 18). So while the workbench is there, it is always
/// shown. From iOS 26 the bar is see-through anyway.
private struct BarOverWorkbench: ViewModifier {
    let beside: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else {
            content.toolbarBackground(beside ? .visible : .automatic, for: .navigationBar)
        }
    }
}

/// The explicit label that the replies are AI generated (《人工智能生成合成内容标识办法》 第四条:
/// a prompt on the interaction screen). Under the title, as its subtitle: a conversation's, and a
/// Bot's chat's or a group's, after what that line already says (`AILabelledSubtitle`).
struct AIContentLabel: View {
    var body: some View {
        Text("内容由 AI 生成")
            .font(.caption2)
            .foregroundStyle(Palette.secondary)
            .lineLimit(1)
    }
}

/// A title's second line that already says something (what a Bot is doing, a group's members),
/// with the AI label after it. The label never gives way: what comes before it is cut first.
struct AILabelledSubtitle<Lead: View>: View {
    @ViewBuilder var lead: Lead

    var body: some View {
        HStack(spacing: 4) {
            lead.lineLimit(1)
            Text(verbatim: "·").font(.caption2).foregroundStyle(Palette.secondary)
            AIContentLabel().fixedSize()
        }
    }
}
