import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The model picker in a blank conversation's top bar (a started one shows its
/// title there: `SessionTitleMenu`): the model, with the line and the reasoning level under it.
/// A tap opens the model list (`ModelSearchSheet`); a model's levels open right under it there,
/// so a model and its level are picked in one go, as in the old menu.
struct ModelPicker: View {
    let model: SessionModel
    let context: ComposerContext
    @Environment(AppModel.self) private var app
    @State private var choosing = false

    var body: some View {
        Button {
            Haptics.tap()
            choosing = true
        } label: { title }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("模型：\(context.modelName(model))") + Text(verbatim: detail.map { ", \($0)" } ?? ""))
        .sheet(isPresented: $choosing) { ModelSearchSheet(model: model, context: context) }
        // MS-03: a provider's key or adapter changed; the catalog the list shows follows.
        .onChange(of: app.modelCatalogRevision) {
            Task { await context.loadCatalog(app: app) }
        }
    }

    /// The full name the catalog publishes (`DeepSeek-V4.1-Flash`), with the line and the level
    /// under it: the bar says exactly what the next turn runs on, and how.
    private var title: some View {
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                Text(context.modelName(model)).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
                    .lineLimit(1).minimumScaleFactor(0.85).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
            }
            if let detail {
                Text(detail).font(.caption2).foregroundStyle(Palette.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: 260)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    /// 「DeepSeek 账号 · Low」: the line, then the level when the model has levels.
    private var detail: String? {
        let parts = [context.lineName(model), context.effortName(model)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// C-109: DeepSeek's `deepseek-flash` served as DeepSeek-V4.1-Flash carries the 「1017」 tag.
    static func is1017(_ choice: ModelChoice) -> Bool {
        ["deepseek-account", "deepseek-official"].contains(choice.provider) && choice.model == "deepseek-flash" && choice.name == "DeepSeek-V4.1-Flash"
    }
}

/// The 「1017」 info tag after the model name.
struct Badge1017: View {
    var body: some View {
        Text("1017").font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
    }
}

/// The model list as a sheet.
struct ModelSearchSheet: View {
    let model: SessionModel
    let context: ComposerContext
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ModelSearchList(model: model, context: context).closeButton(dismiss)
        }
        .presentationDetents([.medium, .large])
    }
}

/// The message input: one rounded bar, the same in a new conversation and an
/// ongoing one. ＋ opens the tray (attachments, references, commands, model and
/// modes). The main button is send / queue or steer (long press: the other) /
/// stop. Typing `/` or `@` opens the candidate panel above it.
struct ComposerView: View {
    let model: SessionModel
    let context: ComposerContext
    /// Text the shell put here (创建你的插件…): added to the draft, not sent.
    var pendingDraft: String?
    var consumeDraft: () -> Void = {}
    var pendingShareFolder: URL?
    var takeShares: () -> [SharedDraft] = { [] }
    /// A question the shell wrote for the reader (询问 AI): sent as soon as the conversation shows.
    var pendingPrompt: String?
    var consumePrompt: () -> Void = {}
    /// Take the keyboard once shown (`fishpocket://new` from a widget).
    var focusOnAppear = false
    var consumeFocus: () -> Void = {}
    /// `/export`: the web downloads the ZIP itself, so this opens the log sheet instead of executing.
    var openLogExport: () -> Void = {}
    /// The input took or lost focus (the new-conversation page makes room around it).
    var focusChanged: (Bool) -> Void = { _ in }
    /// On from opening one of the composer's sheets until it is gone; the conversation's own sheets wait for it.
    var sheetUp: Binding<Bool> = .constant(false)
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.botComposer) private var botComposer
    /// The call button found no Volcengine key: the call settings, as a sheet.
    @State private var callSetup = false
    @State private var callMicrophoneOff = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showCamera = false
    @State private var showFiles = false
    @State private var showModels = false
    @State private var showPermissions = false
    @State private var showTray = false
    @State private var showEditor = false
    /// The draft runs past three lines: offer the full editor.
    @State private var tall = false
    @State private var confirmingPermission: String?
    /// The token whose 「全部」 sheet is open.
    @State private var browsing: CandidateBrowse?
    @State private var visibleCandidateComposer: ObjectIdentifier?
    @State private var panelReturn: (origin: CandidateDraftOrigin, choice: CandidatePanel.ReturnChoice)?

    private struct CandidateDraftOrigin: Equatable {
        let composer: ObjectIdentifier
        let revision: UInt64
        let loaded: Bool
        let bot: BotComposer?
        let hit: TriggerHit
    }

    private struct CandidateBrowse: Identifiable {
        let id = UUID()
        let origin: CandidateDraftOrigin
    }
    /// Runs once the open sheet is gone: the next picker can only present then.
    @State private var afterSheet: (() -> Void)?
    /// The keyboard comes back when the open sheet or picker closes: it was up when ＋ opened
    /// the tray, the tray's choice put text in the draft, or the sheet is one for typing.
    /// Dismissing the tray with nothing chosen leaves the keyboard down.
    @State private var refocus = false
    /// The microphone button found no key: the voice input settings, as a sheet.
    @State private var voiceSetup = false
    @State private var microphoneOff = false
    // The text view owns first responder; SwiftUI has no focused field in this bar.
    @State private var focused = false

    private var composer: ComposerModel { model.composer }
    private var voice: VoiceInput { composer.voice }

    var body: some View {
        presentedComposer
            .onChange(of: showTray) { _, open in trayChanged(open) }
            .onChange(of: showTray || showEditor || browsing != nil) { _, open in
                if open { sheetUp.wrappedValue = true }
            }
            .onChange(of: composer.focusRequest) { focused = true }
            .onChange(of: focused) { _, now in
                if now { voice.mode = false; warmCommands() }
                focusChanged(now)
            }
            // A call or the app leaving the foreground ends the hold without a touch-up.
            .onChange(of: scenePhase) { _, phase in if phase != .active { voice.cancel() } }
            .onAppear { visibleCandidateComposer = ObjectIdentifier(composer) }
            .onChange(of: ObjectIdentifier(composer)) { _, new in
                visibleCandidateComposer = new
            }
            .onDisappear {
                voice.cancel()
                if visibleCandidateComposer == ObjectIdentifier(composer) {
                    visibleCandidateComposer = nil
                    panelReturn = nil
                }
            }
            .onChange(of: pickerUp) { _, open in pickerChanged(open) }
            // Read the commands on demand, then keep the catalog and preferences current.
            .onChange(of: app.commandsRevision) { if context.commandsLoaded { Task { await context.loadCommands(model, app: app) } } }
            .onChange(of: app.revision("permission-presets/catalog-changed")) { Task { await context.loadPermissions(app: app) } }
            .onChange(of: app.settingsRevision) { Task { await context.loadSettings(app: app) } }
    }

    private var presentedComposer: some View {
        attachingSheets(to: attachmentPickers)
    }

    private var attachmentPickers: some View {
        composerContent
        // The library's own identifiers (`photoLibrary`), so the ＋ tray's photo row shows these ticked.
        .photosPicker(isPresented: $showPhotos, selection: $photos, maxSelectionCount: max(1, composer.remainingImageSlots), matching: .any(of: [.images, .videos]), preferredItemEncoding: .current, photoLibrary: .shared())
        .onChange(of: photos) { _, items in
            Task { await loadPhotos(items) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                if let refusal = composer.addImage(image) { app.showToast(refusal) }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            if !folders.isEmpty { app.showToast(String(localized: "只有桌面端支持添加文件夹，请添加单个文件")) }
            composer.addFiles(urls.filter { !folders.contains($0) })
        }
    }

    private var composerContent: some View {
        let trigger = activeTrigger
        return VStack(alignment: .leading, spacing: 8) {
            if let trigger {
                let origin = candidateOrigin(for: trigger)
                CandidatePanel(model: model, context: context, hit: trigger, pick: { candidate in
                    guard currentCandidate(origin), activeTrigger == trigger else { return }
                    pick(candidate, over: trigger)
                }, showAll: {
                    guard currentCandidate(origin), activeTrigger == trigger else { return }
                    refocus = true
                    browsing = CandidateBrowse(origin: origin)
                }, onReturn: { choice in
                    // The child may publish before the parent's initial visibility
                    // callback. Actual Return still requires the active composer.
                    guard candidateOrigin(for: trigger) == origin, activeTrigger == trigger else { return }
                    panelReturn = (origin, choice)
                })
                .id(origin.revision)
            }
            field
                // While held, the bar's own fill over the surface: the waveform's ink, red to cancel.
                .background {
                    if let holdFill {
                        RoundedRectangle(cornerRadius: 28, style: .continuous).fill(holdFill)
                    }
                }
                // The bar turns at the touch; only letting go eases back.
                .animation(voice.holding ? nil : .snappy(duration: 0.18), value: voice.phase)
                .animation(.snappy(duration: 0.18), value: voice.cancelArmed)
                .composerSurface()
                .deskPetObstacle()
        }
        .task(id: pendingDraft) {
            guard let pendingDraft else { return }
            // The same draft again (a Mini App's 让 Agent 修改 chosen twice before sending) is not added twice.
            if pendingDraft.utf16.count > ComposerModel.longTextLimit {
                composer.addLongText(pendingDraft)
            } else if composer.text.isEmpty {
                composer.text = pendingDraft
            } else if !composer.text.contains(pendingDraft) {
                composer.text += "\n" + pendingDraft
            }
            voice.mode = false
            consumeDraft()
        }
        .task(id: pendingShareFolder) {
            guard pendingShareFolder != nil, !Task.isCancelled else { return }
            for share in takeShares() {
                composer.addSharedDraft(share)
            }
        }
        .task(id: pendingPrompt) {
            guard let pendingPrompt else { return }
            consumePrompt()
            voice.mode = false
            composer.send(prompt: pendingPrompt)
        }
        .task(id: focusOnAppear) {
            guard focusOnAppear else { return }
            // After the push and the launch: a field taking focus mid-transition loses it again.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            focused = true
            consumeFocus()
        }
    }

    private func attachingSheets(to content: some View) -> some View {
        content.sheet(isPresented: $showModels) { ModelSearchSheet(model: model, context: context) }
        .sheet(isPresented: $voiceSetup) {
            NavigationStack {
                VoiceInputSettingsPage { voiceSetup = false }
                .closeButton { voiceSetup = false }
            }
        }
        .alert("麦克风权限已关闭", isPresented: $microphoneOff) {
            Button("取消", role: .cancel) {}
            Button("去设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        } message: {
            Text("按住说话需要用麦克风，请在系统设置里打开。")
        }
        .alert("麦克风权限已关闭", isPresented: $callMicrophoneOff) {
            Button("取消", role: .cancel) {}
            Button("去设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        } message: {
            Text("语音通话需要用麦克风，请在系统设置里打开。")
        }
        .sheet(isPresented: $callSetup) {
            NavigationStack {
                VoiceCallSettingsPage {
                    callSetup = false
                    Task {
                        // After the sheet has gone: the call's screen comes up over the conversation.
                        try? await Task.sleep(for: .milliseconds(450))
                        startCall()
                    }
                }
                .closeButton { callSetup = false }
            }
        }
        .sheet(isPresented: trayShown(sizeClass != .regular), onDismiss: sheetClosed) { tray() }
        .sheet(isPresented: $showEditor, onDismiss: sheetClosed) {
            DraftEditor(composer: composer) {
                afterSheet = { send(.preferred) }
                showEditor = false
            }
        }
        .sheet(item: $browsing, onDismiss: sheetClosed) { page in
            CandidateSheet(model: model, context: context, hit: page.origin.hit) { candidate in
                guard browsing?.id == page.id, currentCandidate(page.origin) else { return }
                afterSheet = {
                    guard currentCandidate(page.origin) else { return }
                    pick(candidate, over: page.origin.hit)
                }
                browsing = nil
            }
        }
        .confirmationDialog("访问模式", isPresented: $showPermissions, titleVisibility: .visible) {
            ForEach(context.permissionOptions, id: \.value) { option in
                Button(Self.permissionTitle(option)) { choosePermission(option.value) }
            }
        }
        .permissionConfirmation($confirmingPermission, confirm: applyPermission)
    }

    // A popover has no `onDismiss`, and cannot present a picker until it closes.
    private func trayChanged(_ open: Bool) {
        if open { warmCommands() }
        guard !open, sizeClass == .regular else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            sheetClosed()
        }
    }

    // A picker closing gives the keyboard back when it was up before the picker opened.
    private func pickerChanged(_ open: Bool) {
        if open {
            refocus = refocus || focused
        } else {
            if refocus { focused = true }
            refocus = false
        }
    }

    /// The `/` or `@` token being typed. It needs the keyboard: hiding it folds the panel.
    private var activeTrigger: TriggerHit? {
        guard focused, let hit = TriggerHit.detect(in: composer.text) else { return nil }
        // Once a command claims the draft, a later `/` is text (`@` stays live).
        if hit.trigger == "/", !hit.leading, context.resolve(line: composer.text)?.0.hint != nil { return nil }
        return hit
    }

    /// One compact bar for a new conversation and an ongoing one: ＋, the text, the main button.
    private var field: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Held, the bar *is* the recording bar: one 54 pt capsule with the waveform in it.
            // The attachments step aside with the text, so the fill stays that capsule instead of
            // growing into a tall black box with a thumbnail stranded in its corner.
            if voice.phase == .idle {
                AttachmentRail(composer: composer)
                    .padding(.horizontal, 13)
                    .padding(.top, composer.attachments.isEmpty ? 0 : 6)
                QuoteRail(quotes: composer.quotes) { composer.removeQuote(at: $0) }
                    .padding(.horizontal, 13)
                    .padding(.top, composer.quotes.isEmpty ? 0 : 6)
            }
            if voice.phase == .idle, composer.failedDraftCount > 0 {
                Button("恢复未发送草稿（\(composer.failedDraftCount)）") {
                    composer.restoreNextFailedDraft()
                }
                .font(.footnote)
                .disabled(!composer.canRestoreFailedDraft)
                .padding(.horizontal, 13)
            }
            if let hint = commandHint {
                Text(hint).font(.footnote).foregroundStyle(Palette.secondary)
                    .padding(.horizontal, 17)
                    .padding(.top, 4)
            }
            HStack(alignment: .bottom, spacing: 6) {
                plusButton.holdHidden(voice.phase != .idle)
                if voice.mode {
                    if VoiceInput.ready {
                        HoldToTalk(voice: voice, begin: beginHold, release: releaseHold)
                            .padding(.vertical, 2)
                    } else {
                        voiceSetupPrompt.padding(.vertical, 2)
                    }
                } else {
                    input
                }
                voiceToggle
                mainButton.holdHidden(voice.phase != .idle)
            }
            .overlay(alignment: .topTrailing) {
                if tall && !voice.mode {
                    Button { refocus = true; showEditor = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Palette.secondary)
                            .hitTarget()
                    }
                    .accessibilityLabel("全屏编辑")
                }
            }
        }
        // The buttons' 44 pt areas stand 3 pt past their circles: the insets make up for it, so the bar stays 54 pt.
        .padding(5)
    }

    /// Five lines at most: above the keyboard every line comes out of the timeline, and past
    /// three the expand button leads to a page with the room.
    private var input: some View {
        // Between three lines and four, whatever the text size.
        let threeLines = UIFont.preferredFont(forTextStyle: .body).lineHeight * 3.5 + 2 * InputTextView.composerVerticalInset
        return ComposerInput(
            text: composerDraftBinding(composer),
            focused: $focused,
            placeholder: placeholder,
            composer: composer,
            showToast: { app.showToast($0) },
            // Over the `/` or `@` panel, its first row (`CandidatePanel.ReturnChoice`); otherwise
            // whatever the send button would do, and with nothing to send, nothing.
            sendOnReturn: {
                if let trigger = activeTrigger {
                    guard let panelReturn, panelReturn.origin == candidateOrigin(for: trigger),
                          currentCandidate(panelReturn.origin) else { return }
                    switch panelReturn.choice {
                    case .pick(let candidate): return pick(candidate, over: trigger)
                    case .wait: return
                    case .send: break
                    }
                }
                guard !composer.nothingToSend, !composer.executing else { return }
                send(.preferred)
            }
        )
        .onGeometryChange(for: Bool.self) { $0.size.height > threeLines } action: { tall = $0 }
    }

    /// C-83, shortened: the keyboard's `/` and `@` have the ＋ tray, the queue has its own bar.
    private var placeholder: String {
        composer.planActive ? String(localized: "描述任务") : String(localized: "发消息")
    }

    /// C-84: a leading command taking arguments with none typed yet shows what to write.
    private var commandHint: String? {
        let text = composer.text
        guard text.hasPrefix("/"), let space = text.firstIndex(where: \.isWhitespace),
              text[space...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let (descriptor, _) = context.resolve(line: String(text[..<space])) else { return nil }
        return context.hint(for: descriptor, hasGoal: composer.goal != nil)
    }

    // MARK: Controls

    private var plusButton: some View {
        Button {
            refocus = focused
            showTray = true
        } label: {
            Image(systemName: "plus").font(.system(size: 17, weight: .medium)).foregroundStyle(Palette.ink)
                .frame(width: 38, height: 38).background(Palette.control, in: Circle())
                .hitTarget()
        }
        .accessibilityLabel("添加附件、调用指令、切换模式")
        // A bottom sheet on a phone; with room to spare, a popover at the button.
        .popover(isPresented: trayShown(sizeClass == .regular), arrowEdge: .bottom) {
            // A list has no height of its own to give a popover: the tray says how tall (`ComposerTray.popover`).
            tray(popover: true).frame(width: 380)
                // iPadOS 26 leaves a popover that is up in the light or dark look it opened with;
                // the button's look, passed in, reaches it when the system switches.
                .preferredColorScheme(colorScheme)
                // A popover already sits above the keyboard. iPadOS 26 in landscape still hands its
                // content the keyboard's inset: the list was laid out taller than the popover,
                // shifted up and cut off at both ends.
                .ignoresSafeArea(.keyboard)
        }
    }

    /// One state, shown in whichever form the width calls for.
    private func trayShown(_ here: Bool) -> Binding<Bool> {
        Binding(get: { here && showTray }, set: { if !$0 { showTray = false } })
    }

    private func tray(popover: Bool = false) -> some View {
        ComposerTray(
            model: model, context: context,
            camera: { leaveTray { showCamera = true } },
            photos: { leaveTray { showPhotos = true } },
            files: { leaveTray { showFiles = true } },
            pick: { candidate in leaveTray { pick(candidate, over: nil) } },
            setPermission: applyPermission,
            popover: popover
        )
    }

    /// Leave the tray for a picker, which can only present once the tray is gone.
    private func leaveTray(then next: @escaping () -> Void) {
        afterSheet = next
        showTray = false
    }

    /// While the agent runs, stop stays one tap away: alone with an empty draft (the main
    /// button), and beside send once there is text, in the quieter fill. With nothing typed
    /// the microphone stands where send would be greyed out; voice mode sends on letting go.
    @ViewBuilder
    private var mainButton: some View {
        let empty = composer.nothingToSend
        HStack(spacing: 0) {
            if model.running { stopButton(prominent: empty || voice.mode) }
            if !voice.mode && (!empty || (!model.running && !micOffered)) { sendButton(empty: empty) }
            if callOffered { callButton }
        }
    }

    // MARK: Call

    /// Where send would stand greyed out, with nothing typed and nothing running: a call. A
    /// conversation or a Bot's own chat; not a group, whose members answer on their own, nor a
    /// subagent, which answers its parent.
    private var callOffered: Bool {
        guard !voice.mode, micOffered, !model.running, composer.nothingToSend, model.subagentAddress == nil else { return false }
        if case .room = botComposer { return false }
        return true
    }

    private var callButton: some View {
        Button(action: startCall) {
            Image(systemName: "waveform")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Palette.onInk)
                .frame(width: 38, height: 38)
                .background(Palette.ink, in: Circle())
                .hitTarget()
        }
        .accessibilityLabel("语音通话")
        .transition(.scale(scale: 0.6).combined(with: .opacity))
    }

    /// A call needs the Volcengine key (its settings come up first without one) and the microphone.
    private func startCall() {
        guard VolcSpeech.shared.configured else {
            Haptics.select()
            focused = false
            callSetup = true
            return
        }
        switch MicrophoneAccess.state {
        case .granted: break
        case .denied:
            callMicrophoneOff = true
            return
        case .undecided:
            Task { if await MicrophoneAccess.request() { startCall() } }
            return
        }
        focused = false
        var botId: String?
        var title = app.title(of: model.sessionId)
        if case .bot(let id) = botComposer, let bot = app.botTeam.bot(id) {
            botId = id
            title = bot.name
        }
        CallCenter.shared.start(sessionId: model.sessionId, botId: botId, title: title, app: app)
    }

    // MARK: Voice

    /// Nothing typed: the microphone is offered.
    private var micOffered: Bool {
        composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The bar's fill while held: the waveform's ink, red once letting go would cancel.
    private var holdFill: Color? {
        guard voice.holding else { return nil }
        return voice.cancelArmed ? .red : Palette.ink
    }

    /// Microphone into voice mode, keyboard back out of it.
    @ViewBuilder
    private var voiceToggle: some View {
        if voice.mode {
            Button {
                Haptics.select()
                voice.mode = false
                // The text field is only now coming back: focus it once it is on screen.
                DispatchQueue.main.async { focused = true }
            } label: {
                Image(systemName: "keyboard").font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.ink)
                    .frame(width: 38, height: 38).background(Palette.control, in: Circle())
                    .hitTarget()
            }
            .accessibilityLabel("切换到键盘输入")
            .holdHidden(voice.phase != .idle)
        } else if micOffered {
            Button(action: openVoice) {
                Image(systemName: "wave.3.right").font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.ink)
                    .frame(width: 38, height: 38).background(Palette.control, in: Circle())
                    .hitTarget()
            }
            .accessibilityLabel("切换到语音输入")
        }
    }

    /// Voice mode without a key: the bar says so and opens the setup.
    private var voiceSetupPrompt: some View {
        Button {
            Haptics.select()
            voiceSetup = true
        } label: {
            Text("配置语音转文字")
                .font(.callout.weight(.medium))
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Into voice mode at once; the key and the microphone are asked for when the bar is first used.
    private func openVoice() {
        Haptics.select()
        focused = false
        voice.mode = true
    }

    private func beginHold() {
        // The call has the microphone.
        if CallCenter.shared.active {
            app.showToast(String(localized: "通话中不能按住说话"))
            return
        }
        // The first press asks for the microphone; the system's prompt ends that press.
        switch MicrophoneAccess.state {
        case .granted: break
        case .denied:
            microphoneOff = true
            return
        case .undecided:
            Task { _ = await MicrophoneAccess.request() }
            return
        }
        Haptics.firm()
        Task {
            let failure = await voice.begin(reachedLimit: releaseHold) { message in
                Haptics.error()
                app.showToast(message)
            }
            if let failure { app.showToast(failure) }
        }
    }

    private func releaseHold() {
        Task {
            switch await voice.release() {
            case .text(let text):
                let draft = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
                composer.text = draft.isEmpty ? text : draft + " " + text
                send(.preferred)
            case .cancelled: break
            case .tooShort: app.showToast(String(localized: "说话时间太短"))
            case .empty: app.showToast(String(localized: "没有听清，请再说一次"))
            case .failed(let message): app.showToast(message)
            }
        }
    }

    private func stopButton(prominent: Bool) -> some View {
        Button { Haptics.firm(); Task { await model.cancel() } } label: {
            Image(systemName: "stop.fill").font(.system(size: 13)).foregroundStyle(prominent ? Palette.onInk : Palette.ink)
                .frame(width: 38, height: 38).background(prominent ? Palette.ink : Palette.control, in: Circle())
                .hitTarget()
        }
        .keyboardShortcut(".", modifiers: .command)
        .accessibilityLabel("停止生成")
    }

    private func sendButton(empty: Bool) -> some View {
        let working = composer.executing
        let ready = !empty && !working && !composer.uploadsPending
        return Button { send(.preferred) } label: {
            Group {
                if working { ProgressView().controlSize(.small).tint(Palette.onInk) }
                else { Image(systemName: sendIcon).font(.system(size: 17, weight: .semibold)) }
            }
            .foregroundStyle(ready || working ? Palette.onInk : Palette.faint)
            .frame(width: 38, height: 38)
            .background(ready || working ? Palette.ink : Palette.control, in: Circle())
            .hitTarget()
        }
        // Pending uploads still answer a tap, with the reason (C-87).
        .disabled(empty || working)
        // Plain Return is the input's own (`returnKeySends`): it can tell a pinyin composition apart.
        .keyboardShortcut(.return, modifiers: .command)
        .contextMenu {
            // The other way, a long press away.
            if model.running {
                if context.busyEnter == "steer" {
                    Button { send(.queue) } label: { Label("排队发送", systemImage: "clock") }
                } else {
                    Button { send(.steer) } label: { Label("插话发送", systemImage: "arrow.up") }
                }
            }
        }
        .accessibilityLabel(sendLabel)
        .accessibilityHint(model.running ? (context.busyEnter == "steer" ? "长按可排队发送" : "长按可插话发送") : "")
    }

    /// A plain message while the agent runs goes by the busy-Enter preference; commands run at once.
    private var goesToBusyAgent: Bool {
        model.running && !composer.text.trimmingCharacters(in: .whitespaces).hasPrefix("/")
    }

    /// Steering is just talking to the agent while it works: the plain send. Only a send that
    /// will wait for the turn to end (the person chose 「排队」) looks different.
    private var queues: Bool { goesToBusyAgent && context.busyEnter != "steer" }

    private var sendLabel: LocalizedStringKey { queues ? "排队发送" : "发送消息" }

    private var sendIcon: String { queues ? "clock" : "arrow.up" }

    // MARK: Sending

    /// The `/` catalog is read when the composer is first used (focus, the tray), not with the page.
    private func warmCommands() {
        guard !context.commandsLoaded else { return }
        Task { await context.loadCommands(model, app: app) }
    }

    private func send(_ gesture: ComposerModel.Gesture) {
        let trimmed = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The client's own commands, typed bare.
        if composer.attachments.isEmpty, trimmed == "/model" || trimmed == "/file" {
            composer.text = ""
            if trimmed == "/model" { showModels = true } else { showFiles = true }
            return
        }
        // Reading the catalog must not submit a mutable draft from the completion handler.
        // Let the next explicit Send use the catalog; failure must not turn a command into chat text.
        if trimmed.hasPrefix("/"), !context.commandsLoaded {
            let draft = composer.text
            Task {
                await context.loadCommands(model, app: app)
                guard composer.text == draft else { return }
                app.showToast(context.commandsLoaded
                    ? String(localized: "命令列表已就绪，请再次发送")
                    : String(localized: "未能读取命令列表，草稿已保留"))
            }
            return
        }
        // Bare `/permission` picks from the list, as the web's popup does (with an argument it executes).
        if composer.attachments.isEmpty, !context.permissionOptions.isEmpty, !trimmed.contains(where: \.isWhitespace),
           context.resolve(line: trimmed)?.0.builtinName == "permission" {
            composer.text = ""
            showPermissions = true
            return
        }
        if composer.attachments.isEmpty, context.resolve(line: trimmed)?.0.builtinName == "export" {
            composer.text = ""
            openLogExport()
            return
        }
        Haptics.tap()
        composer.submit(gesture, context: context) { if focused { clearFocusedTextInput() } }
    }

    // MARK: Candidates (C-98…C-103)

    private func candidateOrigin(for hit: TriggerHit) -> CandidateDraftOrigin {
        CandidateDraftOrigin(composer: ObjectIdentifier(composer), revision: composer.candidateDraftRevision,
                             loaded: model.loaded, bot: botComposer, hit: hit)
    }

    private func currentCandidate(_ origin: CandidateDraftOrigin) -> Bool {
        visibleCandidateComposer == origin.composer && candidateOrigin(for: origin.hit) == origin
            && TriggerHit.detect(in: composer.text) == origin.hit
    }

    /// `hit`: the token the choice replaces; nil (the ＋ tray) adds to the draft.
    private func pick(_ candidate: Candidate, over hit: TriggerHit?) {
        Haptics.select()
        // Mid-composition, a binding change alone would leave the old text on screen.
        if focused { clearFocusedTextInput() }
        func fill(_ replacement: String) {
            let text = composer.text
            if let hit {
                composer.text = hit.replacing(in: text, with: replacement)
            } else if !replacement.isEmpty {
                voice.mode = false
                composer.text = text.isEmpty || text.last?.isWhitespace == true ? text + replacement : text + " " + replacement
                // From the tray: the draft has new text to carry on typing after.
                refocus = true
            }
        }
        switch candidate {
        case .command(let row):
            switch row.kind {
            case .file:
                fill("")
                showFiles = true
            case .model:
                fill("")
                showModels = true
            case .host(let descriptor):
                if descriptor.builtinName == "permission", !context.permissionOptions.isEmpty {
                    fill("")
                    showPermissions = true
                } else if descriptor.builtinName == "export" {
                    fill("")
                    openLogExport()
                } else if descriptor.hint != nil {
                    // A command taking arguments: its token opens the draft, the hint says what follows.
                    fill("/\(descriptor.name) ")
                } else {
                    fill("")
                    composer.runDetached("/\(descriptor.name)")
                }
            }
        case .insert(let text, let keepOpen):
            fill(keepOpen ? text : text + " ")
        case .reference(let title, let mention):
            fill(composer.addMention(title: title, raw: mention) + " ")
        }
    }

    /// A sheet is gone: run what it left behind; the keyboard returns if `refocus` says so and no picker took over.
    private func sheetClosed() {
        sheetUp.wrappedValue = false
        let next = afterSheet
        afterSheet = nil
        next?()
        // A picker that took over decides when it closes.
        guard !pickerUp else { return }
        if refocus && !showPermissions { focused = true }
        refocus = false
    }

    private var pickerUp: Bool { showPhotos || showCamera || showFiles || showModels }

    // MARK: Permission (C-110)

    private func choosePermission(_ value: String) {
        guard value != model.permission else { return }
        Haptics.select()
        if Self.needsConfirmation(value) {
            confirmingPermission = value
        } else {
            applyPermission(value)
        }
    }

    /// The modes that ask the user less: entering one takes a second, deliberate tap.
    static func needsConfirmation(_ value: String) -> Bool {
        value == "danger-full-access" || value == "auto"
    }

    private func applyPermission(_ value: String) {
        Task {
            do {
                try await model.executeCommand("/permission \(value)")
                // A command raises no timeline event that would re-read the mode.
                model.refreshProjections()
            } catch { app.showToast(composer.errorText(error)) }
        }
    }

    /// Menu rows: `auto` is experimental (the web's EXP badge).
    static func permissionTitle(_ option: (value: String, name: String)) -> String {
        option.value == "auto" ? permissionName(option) + "  EXP" : permissionName(option)
    }

    static func permissionName(_ option: (value: String, name: String)) -> String {
        switch option.value {
        case "read-only": String(localized: "仅可查看")
        case "workspace-write": String(localized: "工作区内修改")
        case "danger-full-access": String(localized: "完全权限")
        case "auto": String(localized: "自动审查")
        default: option.name
        }
    }

    static func permissionIcon(_ value: String) -> String {
        switch value {
        case "read-only": "eye"
        case "workspace-write": "pencil"
        case "danger-full-access": "exclamationmark.shield"
        case "auto": "wand.and.stars"
        default: "lock.shield"
        }
    }

    // MARK: Attachments

    private func loadPhotos(_ items: [PhotosPickerItem]) async {
        var refusal: String?
        for item in items {
            if item.isMovie {
                // Videos go up as files, the way the web sends them; the card shows while the library reads one.
                composer.readMovie { started in try await item.loadMovie(started: started) }
                composer.noteLibraryAsset(item.itemIdentifier)
                continue
            }
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            if let reason = composer.addImage(data: data) { refusal = reason } else { composer.noteLibraryAsset(item.itemIdentifier) }
        }
        photos = []
        if let refusal { app.showToast(refusal) }
    }
}

extension PhotosPickerItem {
    /// A video from the library: it joins the draft as a file (`PickedMovie`), not an image.
    var isMovie: Bool { supportedContentTypes.contains { $0.conforms(to: .movie) } }

    /// Read a video out of the library into a file of its own (`PickedMovie.stage`).
    /// `started` gets the library's progress at once: how far an iCloud download or the
    /// copy is, and `cancel()` to stop it.
    @MainActor
    func loadMovie(started: (Progress) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            started(loadTransferable(type: PickedMovie.self) { result in
                continuation.resume(with: result.flatMap { movie in
                    movie.map { .success($0.url) } ?? .failure(CocoaError(.fileReadUnknown))
                })
            })
        }
    }
}

/// The camera, for a photo straight into the draft (C-104).
struct CameraPicker: UIViewControllerRepresentable {
    let captured: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.captured(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

private struct ComposerInput: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let placeholder: String
    let composer: ComposerModel
    let showToast: (String) -> Void
    let sendOnReturn: () -> Void

    func makeUIView(context: Context) -> InputTextView {
        let view = InputTextView()
        view.backgroundColor = .clear
        // Make the visible input's padding part of the native tap target.
        view.textContainerInset = UIEdgeInsets(top: InputTextView.composerVerticalInset, left: 0,
                                               bottom: InputTextView.composerVerticalInset, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.scrollsToTop = false
        view.font = UIFont.preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = UIColor(Palette.ink)
        view.tintColor = UIColor(Palette.ink)
        view.prompt.textColor = .placeholderText
        view.delegate = context.coordinator
        view.focusWindowChanged = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.scheduleFocusUpdate(for: view)
        }
        ImagePaste.attach(to: view, into: composer, showToast: showToast)
        ReturnKey.attach(to: view, action: context.coordinator.returnKey)
        return view
    }

    func updateUIView(_ view: InputTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.input = self
        coordinator.returnKey.run = sendOnReturn
        view.prompt.text = placeholder
        view.accessibilityLabel = placeholder

        // UIKit owns the text while typing. Only replace it for changes initiated by the app.
        if view.markedTextRange == nil, view.text != text {
            view.text = text
            view.selectedRange = NSRange(location: text.utf16.count, length: 0)
            if text.isEmpty { view.setContentOffset(.zero, animated: false) }
            view.keepCaretVisible()
        }
        view.prompt.isHidden = !view.text.isEmpty
        coordinator.scheduleFocusUpdate(for: view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: InputTextView, context: Context) -> CGSize? {
        uiView.fittedSize(width: proposal.width)
    }

    func makeCoordinator() -> Coordinator { Coordinator(input: self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var input: ComposerInput
        let returnKey = ReturnKey.Action()
        private var focusUpdateQueued = false

        init(input: ComposerInput) { self.input = input }

        func scheduleFocusUpdate(for view: InputTextView) {
            guard view.isFirstResponder != input.focused, !focusUpdateQueued else { return }
            focusUpdateQueued = true
            // Do not change first responder or update a binding inside updateUIView.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                self.focusUpdateQueued = false
                guard let view, let window = view.window else { return }
                // Re-read the binding after any native edit or dismissal during the render pass.
                if self.input.focused {
                    if window.isKeyWindow && !view.isFirstResponder { view.becomeFirstResponder() }
                } else if view.isFirstResponder {
                    view.resignFirstResponder()
                }
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            (textView as? InputTextView)?.didBeginEditing()
            if !input.focused { input.focused = true }
            (textView as? InputTextView)?.keepCaretVisible()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if input.focused { input.focused = false }
        }

        func textViewDidChange(_ textView: UITextView) {
            if input.text != textView.text { input.text = textView.text }
            textView.invalidateIntrinsicContentSize()
            (textView as? InputTextView)?.keepCaretVisible()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard textView.selectedRange.length == 0 else { return }
            (textView as? InputTextView)?.keepCaretVisible()
        }
    }
}

final class InputTextView: UITextView {
    static let composerVerticalInset: CGFloat = 11
    let prompt = UILabel()
    private(set) var editingSession = 0
    var focusWindowChanged: (() -> Void)?
    private var revealCaret = false
    private var lastLayoutSize = CGSize.zero

    init() {
        super.init(frame: .zero, textContainer: nil)
        contentInsetAdjustmentBehavior = .never
        bounces = false
        prompt.isAccessibilityElement = false
        prompt.isUserInteractionEnabled = false
        prompt.adjustsFontForContentSizeCategory = true
        prompt.font = UIFont.preferredFont(forTextStyle: .body)
        addSubview(prompt)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)),
                                                   name: UIWindow.didBecomeKeyNotification, object: window)
        }
        focusWindowChanged?()
    }

    @objc private func windowBecameKey(_ notification: Notification) { focusWindowChanged?() }

    func didBeginEditing() { editingSession &+= 1 }

    func fittedSize(width: CGFloat?) -> CGSize? {
        guard let width, width > 0, width.isFinite else { return nil }
        let line = (font ?? UIFont.preferredFont(forTextStyle: .body)).lineHeight
        let height = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let padding = textContainerInset.top + textContainerInset.bottom
        return CGSize(width: width, height: min(ceil(line * 5 + padding), max(ceil(line + padding), ceil(height))))
    }

    func keepCaretVisible() {
        revealCaret = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        prompt.frame = bounds.inset(by: textContainerInset)
        let resized = lastLayoutSize != bounds.size
        lastLayoutSize = bounds.size
        guard revealCaret || resized else { return }
        revealCaret = false
        guard isFirstResponder, !isTracking, !isDecelerating, bounds.height > 0,
              selectedRange.length == 0, let position = selectedTextRange?.end else { return }
        let caret = caretRect(for: position)
        guard !caret.isEmpty, caret.minY.isFinite, caret.maxY.isFinite else { return }
        var offset = contentOffset
        if caret.minY < bounds.minY {
            offset.y = max(-adjustedContentInset.top, caret.minY)
        } else if caret.maxY > bounds.maxY {
            // TextKit can return the insertion rect before updating the scroll view's
            // content extent. scrollRectToVisible clamps to that old extent and may
            // leave the final line hidden. Scroll just far enough for the actual caret.
            offset.y += caret.maxY - bounds.maxY
        } else { return }
        setContentOffset(offset, animated: false)
    }
}

private func composerDraftBinding(_ composer: ComposerModel) -> Binding<String> {
    Binding(get: { composer.text }, set: { composer.editDraft($0) })
}

/// The draft on a page of its own, for text too long for the input.
private struct DraftEditor: View {
    @Bindable var composer: ComposerModel
    let send: () -> Void
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                QuoteRail(quotes: composer.quotes) { composer.removeQuote(at: $0) }
                    .padding(.horizontal, 17)
                    .padding(.top, composer.quotes.isEmpty ? 0 : 8)
                DraftDeskPet(composer: composer)
                TextEditor(text: composerDraftBinding(composer))
                    .font(.body)
                    .inkTint()
                    .focused($focused)
                    .pastesAttachments(focused: focused, into: composer)
                    .padding(.horizontal, 12)
                    .scrollContentBackground(.hidden)
            }
                .modifier(DeskPetTouchTracking())
                .background(Palette.background)
                .navigationTitle("编辑消息")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("收起") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("发送", action: send).disabled(composer.nothingToSend)
                    }
                }
                .steadyBar()
                .onAppear { focused = true }
        }
        .presentationDetents([.large])
    }
}

extension View {
    /// The alert before entering a mode that asks the user less (C-110). `pending` is the
    /// mode waiting for the answer; a presented view keeps its own, an alert can't reach across a sheet.
    func permissionConfirmation(_ pending: Binding<String?>, confirm: @escaping (String) -> Void) -> some View {
        let auto = pending.wrappedValue == "auto"
        return alert(
            auto ? "确认启用自动审查（实验）？" : "确认启用完全权限？",
            isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
            presenting: pending.wrappedValue
        ) { value in
            Button("取消", role: .cancel) {}
            Button(auto ? "启用自动审查" : "启用完全权限", role: .destructive) { confirm(value) }
        } message: { _ in
            Text("启用后，智能体将减少确认步骤，并且可以直接执行更多操作，包括敏感操作、文件修改或外部命令。仅建议在你信任当前任务时使用。")
        }
    }
}

/// A bottom sheet as tall as its content (approval, question, confirmation):
/// large corner radius, page background; content taller than the screen scrolls.
struct FittedSheet: ViewModifier {
    @State private var height: CGFloat = 320

    func body(content: Content) -> some View {
        ScrollView {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { LayoutLoopGuard.tick("FittedSheet.height"); height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(height)])
        .presentationCornerRadius(36)
        .presentationDragIndicator(.hidden)
        .presentationBackground(Palette.background)
    }
}

extension View {
    func fittedSheet() -> some View { modifier(FittedSheet()) }
}

private extension View {
    /// The bar's buttons step aside while it is held: still there, so nothing moves.
    func holdHidden(_ hidden: Bool) -> some View {
        opacity(hidden ? 0 : 1).allowsHitTesting(!hidden)
    }
}
