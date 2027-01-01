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
    var voiceInFront: () -> Bool = { false }
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.botComposer) private var botComposer
    /// The call button found no Volcengine key: the call settings, as a sheet.
    @State private var callSetup = false
    @State private var callMicrophoneOff = false
    @State private var attachmentOwner: ComposerModel?
    @State private var pickerOrigin: ComposerModel.AttachmentPick?
    private enum PickerPanel { case photos, camera, files }
    @State private var pickerPanel: PickerPanel?
    @State private var pickerPhotos: [PhotosPickerItem] = []
    @State private var showModels = false
    @State private var showPermissions = false
    @State private var showTray = false
    @State private var showEditor = false
    @State private var editorProbe = ComposerEditorProbe()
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
    @State private var voiceAttempt: VoiceAttempt?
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
            .onChange(of: scenePhase) { _, phase in if phase != .active { cancelHold() } }
            .onChange(of: monitoredVoiceRoute) { _, _ in voiceRouteChanged() }
            .onAppear {
                connectAttachmentOwner()
                visibleCandidateComposer = ObjectIdentifier(composer)
            }
            .onChange(of: ObjectIdentifier(composer)) { _, new in
                if let attempt = voiceAttempt, attempt.route.composer != new { cancelHold() }
                connectAttachmentOwner()
                visibleCandidateComposer = new
            }
            .onDisappear {
                if voiceAttempt?.route.composer == ObjectIdentifier(composer) { cancelHold() }
                disconnectAttachmentOwner()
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
        // Key only the presentation host, never the text editor. Even when SwiftUI
        // refreshes a modifier's callbacks they can only refer to this presentation.
        composerContent.background {
            if let origin = pickerOrigin {
                attachmentPresenter(for: origin).id(ObjectIdentifier(origin))
            }
        }
    }

    private func attachmentPresenter(for origin: ComposerModel.AttachmentPick) -> some View {
        Color.clear.allowsHitTesting(false)
            // Use the library's own identifiers so the tray can show selected items.
            .photosPicker(isPresented: presenting(.photos, for: origin), selection: photoSelection(for: origin),
                          maxSelectionCount: max(1, composer.remainingImageSlots), matching: .any(of: [.images, .videos]),
                          preferredItemEncoding: .current, photoLibrary: .shared())
            .fullScreenCover(isPresented: presenting(.camera, for: origin)) {
                CameraPicker { image in
                    guard claimPicker(origin) else { return }
                    if let refusal = composer.addImage(image) { app.showToast(refusal) }
                }
                .ignoresSafeArea()
            }
            .fileImporter(isPresented: presenting(.files, for: origin), allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result, !urls.isEmpty, claimPicker(origin) else { return }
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
                afterSheet = onCurrentDraft { send(.preferred) }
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
        guard focused, editorProbe.triggerReady, !showEditor, !composer.referenceDraftNeedsReview,
              let hit = TriggerHit.detect(in: composer.text) else { return nil }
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
                    voice.mode = false
                    composer.restoreNextFailedDraft()
                }
                .font(.footnote)
                .disabled(!composer.canRestoreFailedDraft)
                .padding(.horizontal, 13)
            }
            if composer.referenceDraftNeedsReview && !voice.mode {
                DraftReferenceReview(composer: composer, probe: editorProbe).padding(.horizontal, 13)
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
                    Button {
                        guard editorProbe.allows(composer) else { return }
                        refocus = true
                        focused = false
                        showEditor = true
                    } label: {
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
            draft: composer.referenceDraft,
            focused: $focused,
            placeholder: placeholder,
            composer: composer,
            probe: editorProbe,
            showToast: { app.showToast($0) },
            // Over the `/` or `@` panel, its first row (`CandidatePanel.ReturnChoice`); otherwise
            // whatever the send button would do, and with nothing to send, nothing.
            sendOnReturn: {
                guard !showEditor, !showTray, browsing == nil else { return }
                if TriggerHit.detect(in: composer.text) != nil {
                    guard editorProbe.triggerReady, editorProbe.allows(composer, requireTail: true) else { return }
                }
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
        .id(ObjectIdentifier(composer))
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
            camera: { presentAttachmentPicker(.camera, fromTray: true) },
            photos: { presentAttachmentPicker(.photos, fromTray: true) },
            files: { presentAttachmentPicker(.files, fromTray: true) },
            pick: { candidate in leaveTray(then: onCurrentDraft { pick(candidate, over: nil) }) },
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

    private func voiceFailed(_ error: Error) {
        guard !(error is CancellationError), !app.isRetired else { return }
        let failure = SpeechFailure(error)
        switch failure.action {
        case .microphone: microphoneOff = true
        case .settings:
            let generation = app.generation
            let session = model.sessionId
            app.showToast(failure.message, action: String(localized: "语音输入")) {
                guard !app.isRetired, app.generation == generation, voiceRoute != nil,
                      model.sessionId == session, voice.phase == .idle else { return }
                voiceSetup = true
            }
        case .retry: app.showToast(failure.message)
        }
    }

    /// Into voice mode at once; the key and the microphone are asked for when the bar is first used.
    private func openVoice() {
        Haptics.select()
        focused = false
        voice.mode = true
    }

    private struct VoiceRoute: Equatable {
        let composer, session, context: ObjectIdentifier
        let bot: BotComposer?
        let address: JSON?
        let generation, catalog, settings, commands: Int
        let plan: Bool
        let team: Bool?
        let provider, model, effort, permission: String?
        let source, busyEnter: String
        let running: Bool
        let observedTurn: Int?
        let started: Date?
    }

    private struct VoiceAttempt {
        let press: VoicePress
        let input: VoiceInput
        let route: VoiceRoute
        let revision: UInt64
        var invalidated = false
        var released = false
    }

    private var voiceRoute: VoiceRoute? {
        guard visibleCandidateComposer == ObjectIdentifier(composer), scenePhase == .active, voiceInFront(),
              voice.mode, model.loaded, model.modelCatalog === context,
              botComposer != nil || app.currentSession == model.sessionId,
              !focused, !sheetUp.wrappedValue, !showTray, !showEditor, browsing == nil, !pickerUp,
              !showPermissions, confirmingPermission == nil, !callSetup, !voiceSetup, !CallCenter.shared.active,
              app.pendingDrafts[model.sessionId] == nil, app.pendingPrompts[model.sessionId] == nil,
              app.pendingShares[model.sessionId]?.isEmpty != false else { return nil }
        let selection = context.selection(model)
        return VoiceRoute(composer: ObjectIdentifier(composer), session: ObjectIdentifier(model),
                          context: ObjectIdentifier(context), bot: botComposer, address: model.subagentAddress,
                          generation: app.generation, catalog: app.modelCatalogRevision, settings: app.settingsRevision,
                          commands: app.commandsRevision, plan: composer.planActive, team: composer.teamEnabled,
                          provider: selection?.provider, model: selection?.model, effort: selection?.effort,
                          permission: model.permission, source: VoicePreferences.shared.source.rawValue,
                          busyEnter: context.busyEnter, running: model.running,
                          observedTurn: model.observedTurn, started: model.runningSince)
    }

    private var monitoredVoiceRoute: VoiceRoute? {
        guard let attempt = voiceAttempt, !attempt.invalidated || attempt.input.phase != .idle else { return nil }
        return voiceRoute
    }

    private func voiceRouteChanged() {
        guard let attempt = voiceAttempt, attempt.route != voiceRoute else { return }
        // Do not keep recording off screen. A busy turn ending, on the other hand,
        // invalidates auto-send but need not lose the words already being spoken.
        if (attempt.input.holding && !mayFinish(attempt)) || attempt.route.source != VoicePreferences.shared.source.rawValue {
            cancelHold()
        } else if !attempt.invalidated {
            voiceAttempt?.invalidated = true
        }
    }

    private func mayFinish(_ attempt: VoiceAttempt) -> Bool {
        guard let now = voiceRoute, voiceAttempt?.press === attempt.press, attempt.press.connected else { return false }
        let original = attempt.route
        return now.composer == original.composer && now.context == original.context && now.session == original.session
            && now.bot == original.bot && now.address == original.address && now.generation == original.generation
            && now.source == original.source && now.catalog == original.catalog && now.settings == original.settings
    }

    private func currentHold(_ attempt: VoiceAttempt) -> Bool {
        voiceAttempt?.press === attempt.press && voiceAttempt?.invalidated == false
            && attempt.input === voice && attempt.press.connected && voiceRoute == attempt.route
    }

    private func cancelHold() {
        guard let attempt = voiceAttempt else { return }
        voiceAttempt = nil
        if attempt.input.recordingID == attempt.press.id { attempt.input.cancel() }
    }

    private func beginHold(_ press: VoicePress) {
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
        guard voice.phase == .idle, let route = voiceRoute, press.connected else { return }
        let attempt = VoiceAttempt(press: press, input: voice, route: route, revision: composer.voiceDraftRevision)
        voiceAttempt = attempt
        Haptics.firm()
        Task {
            guard currentHold(attempt), composer.voiceDraftRevision == attempt.revision else { return }
            let failure = await voice.begin(id: press.id, reachedLimit: { self.releaseHold(press, false) }) { error in
                guard self.currentHold(attempt) else { return }
                Haptics.error()
                self.voiceFailed(error)
            }
            if let failure, currentHold(attempt) { voiceFailed(failure) }
        }
    }

    private func releaseHold(_ press: VoicePress, _ interrupted: Bool) {
        guard let attempt = voiceAttempt, attempt.press === press else { return }
        // A lift before the begin task ran must revoke it, not start a hands-free recording.
        if interrupted { cancelHold(); return }
        guard !attempt.released else { return }
        if voice.phase == .idle { cancelHold(); return }
        guard voice.holding, voice.recordingID == press.id else { return }
        voiceAttempt?.released = true
        Task {
            guard voice.recordingID == press.id, voice.holding else { return }
            guard mayFinish(attempt) else { cancelHold(); return }
            switch await voice.release() {
            case .text(let text):
                composer.submitVoice(text, revision: attempt.revision, context: context) {
                    self.currentHold(attempt)
                }
            case .cancelled: break
            case .tooShort: app.showToast(String(localized: "说话时间太短"))
            case .empty: app.showToast(String(localized: "没有听清，请再说一次"))
            case .failed(let error): if currentHold(attempt) { voiceFailed(error) }
            }
        }
    }

    private func stopButton(prominent: Bool) -> some View {
        let observed = model.observedTurn
        return Button { Haptics.firm(); Task { await model.cancel(observed: observed) } } label: {
            Image(systemName: "stop.fill").font(.system(size: 13)).foregroundStyle(prominent ? Palette.onInk : Palette.ink)
                .frame(width: 38, height: 38).background(prominent ? Palette.ink : Palette.control, in: Circle())
                .hitTarget()
        }
        .keyboardShortcut(".", modifiers: .command)
        .accessibilityLabel("停止生成")
    }

    private func sendButton(empty: Bool) -> some View {
        let working = composer.executing
        let ready = !empty && !working && !composer.uploadsPending && !composer.referenceDraftNeedsReview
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
        .disabled(empty || working || composer.referenceDraftNeedsReview)
        // Plain Return is the input's own (`returnKeySends`): it can tell a pinyin composition apart.
        .keyboardShortcut(.return, modifiers: .command)
        .contextMenu {
            // The other way, a long press away.
            if model.running {
                if context.busyEnter == "steer" {
                    Button { send(.queue) } label: { Label("排队发送", systemImage: "clock") }
                } else if let observed = model.observedTurn {
                    Button {
                        guard model.running, observed == model.observedTurn else {
                            app.showToast(String(localized: "暂时不可用，请重新打开菜单重试"))
                            return
                        }
                        send(.steer)
                    } label: { Label("插话发送", systemImage: "arrow.up") }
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
        guard !showEditor, !composer.referenceDraftNeedsReview, editorProbe.allows(composer) else { return }
        let trimmed = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The client's own commands, typed bare.
        if composer.attachments.isEmpty, trimmed == "/model" || trimmed == "/file" {
            composer.text = ""
            if trimmed == "/model" { showModels = true } else { presentAttachmentPicker(.files) }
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
        // This editor renders the model clear. Never unmark or clear an unrelated first responder.
        composer.submit(gesture, context: context) {}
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

    /// A panel pick replaces the exact live trigger. A tray pick appends with
    /// optional padding; only a Host session row can introduce a binding.
    private func pick(_ candidate: Candidate, over hit: TriggerHit?) {
        guard visibleCandidateComposer == ObjectIdentifier(composer), !composer.referenceDraftNeedsReview,
              !showEditor, !showTray, browsing == nil,
              (hit == nil && voice.mode) || editorProbe.allows(composer, requireTail: hit != nil) else { return }
        let draft = composer.referenceDraft
        let range: NSRange
        let pad: Bool
        if let hit {
            guard let token = hit.replacementRange(in: draft.text) else { return }
            range = token
            pad = false
        } else {
            range = NSRange(location: draft.text.utf16.count, length: 0)
            pad = !draft.text.isEmpty && draft.text.last?.isWhitespace != true
        }
        @discardableResult
        func apply(_ next: SessionMentionDraft?) -> Bool {
            guard let next, composer.adoptReferenceDraft(next, at: draft.revision, needsReview: false, userEdit: false)
            else {
                app.showToast(String(localized: "无法核实所选内容，请重新选择"))
                return false
            }
            Haptics.select()
            if hit == nil { voice.mode = false; refocus = true }
            return true
        }
        @discardableResult
        func fill(_ replacement: String) -> Bool {
            if hit == nil && replacement.isEmpty { return true }
            return apply(try? draft.replacing(range, with: (pad ? " " : "") + replacement, at: draft.revision))
        }
        switch candidate {
        case .command(let row):
            switch row.kind {
            case .file:
                guard fill("") else { return }
                presentAttachmentPicker(.files)
            case .model:
                guard fill("") else { return }
                showModels = true
            case .host(let descriptor):
                if descriptor.builtinName == "permission", !context.permissionOptions.isEmpty {
                    guard fill("") else { return }
                    showPermissions = true
                } else if descriptor.builtinName == "export" {
                    guard fill("") else { return }
                    openLogExport()
                } else if descriptor.hint != nil {
                    // A command taking arguments: its token opens the draft, the hint says what follows.
                    fill("/\(descriptor.name) ")
                } else {
                    guard fill("") else { return }
                    composer.runDetached("/\(descriptor.name)")
                }
            }
        case .insert(let text, let keepOpen):
            fill(keepOpen ? text : text + " ")
        case .reference(let title, let sessionID, let mention):
            apply(try? draft.selecting(range, title: title, sessionID: sessionID, raw: mention,
                                       leadingSpace: pad, at: draft.revision))
        }
    }

    /// The tray may dismiss asynchronously. The editor sheet's Send is also
    /// one explicit request, never authorization to take a later draft.
    private func onCurrentDraft(_ action: @escaping () -> Void) -> () -> Void {
        let owner = ObjectIdentifier(composer)
        let draft = composer.referenceDraft
        let bot = botComposer
        let generation = composer.voiceDraftRevision
        return {
            guard visibleCandidateComposer == owner, ObjectIdentifier(composer) == owner, botComposer == bot,
                  composer.referenceDraft.matches(body: draft.text, revision: draft.revision),
                  composer.voiceDraftRevision == generation,
                  !showTray, !showEditor, browsing == nil else { return }
            action()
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

    private var pickerUp: Bool { pickerPanel != nil || showModels }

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

    private func connectAttachmentOwner() {
        guard attachmentOwner !== composer else { return }
        attachmentOwner?.endAttachmentPicks()
        attachmentOwner = composer
        pickerOrigin = nil
        pickerPanel = nil
        pickerPhotos = []
    }

    private func disconnectAttachmentOwner() {
        // A full-screen presentation can temporarily hide its own presenter.
        guard attachmentOwner === composer, pickerPanel == nil, !showEditor, !showTray else { return }
        composer.endAttachmentPicks()
        attachmentOwner = nil
        pickerOrigin = nil
        pickerPhotos = []
    }

    private func presentAttachmentPicker(_ panel: PickerPanel, fromTray: Bool = false) {
        let origin = composer.beginAttachmentPick()
        let present = { [self] in
            guard attachmentOwner === composer, composer.ownsAttachmentPick(origin) else { return }
            pickerPhotos = []
            pickerOrigin = origin
            pickerPanel = panel
        }
        if fromTray { leaveTray(then: present) } else { present() }
    }

    private func presenting(_ panel: PickerPanel, for origin: ComposerModel.AttachmentPick) -> Binding<Bool> {
        Binding(get: { pickerOrigin === origin && pickerPanel == panel }, set: { shown in
            // The system may dismiss before delivering the result. Keep the original
            // ticket, but never let a late dismissal close the next presentation.
            if !shown, pickerOrigin === origin, pickerPanel == panel { pickerPanel = nil }
        })
    }

    private func photoSelection(for origin: ComposerModel.AttachmentPick) -> Binding<[PhotosPickerItem]> {
        // Each presentation appends a new batch, not an editable shared selection.
        Binding(get: { pickerOrigin === origin ? pickerPhotos : [] }, set: { items in
            guard !items.isEmpty, claimPicker(origin) else { return }
            pickerPhotos = items
            Task { await loadPhotos(items, origin: origin) }
        })
    }

    private func claimPicker(_ origin: ComposerModel.AttachmentPick) -> Bool {
        guard attachmentOwner === composer, pickerOrigin === origin, composer.claimAttachmentPick(origin) else {
            app.showToast(String(localized: "草稿已切换，请重新选择附件"))
            return false
        }
        return true
    }

    private func loadPhotos(_ items: [PhotosPickerItem], origin: ComposerModel.AttachmentPick) async {
        var refusal: String?
        for item in items {
            guard composer.ownsAttachmentPick(origin) else {
                refusal = String(localized: "草稿已切换，请重新选择附件")
                break
            }
            if item.isMovie {
                // Videos go up as files, the way the web sends them; the card shows while the library reads one.
                composer.readMovie { started in try await item.loadMovie(started: started) }
                composer.noteLibraryAsset(item.itemIdentifier)
                continue
            }
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            guard composer.ownsAttachmentPick(origin) else {
                refusal = String(localized: "草稿已切换，请重新选择附件")
                break
            }
            if let reason = composer.addImage(data: data) { refusal = reason } else { composer.noteLibraryAsset(item.itemIdentifier) }
        }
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

/// Bound to one concrete editor. Neither a transient search field nor another
/// window's first responder is evidence about this composer.
@MainActor @Observable
private final class ComposerEditorProbe {
    @ObservationIgnored weak var coordinator: ComposerInput.Coordinator?
    var triggerReady = false

    func allows(_ composer: ComposerModel, requireTail: Bool = false) -> Bool {
        coordinator?.allows(composer, requireTail: requireTail) == true
    }
}

private struct ComposerInput: UIViewRepresentable {
    let draft: SessionMentionDraft
    @Binding var focused: Bool
    let placeholder: String
    let composer: ComposerModel
    let probe: ComposerEditorProbe
    let showToast: (String) -> Void
    let sendOnReturn: (() -> Void)?
    var reportPetKeys = false
    var expanded: Bool { sendOnReturn == nil }

    func makeUIView(context: Context) -> InputTextView {
        let view = InputTextView()
        view.backgroundColor = .clear
        if expanded {
            view.bounces = true
            view.prompt.isHidden = true
        } else {
            // Make the visible input's padding part of the native tap target.
            view.textContainerInset = UIEdgeInsets(top: InputTextView.composerVerticalInset, left: 0,
                                                   bottom: InputTextView.composerVerticalInset, right: 0)
            view.textContainer.lineFragmentPadding = 0
        }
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
        // The full editor keeps native Return/newlines and the existing pet key feedback.
        if !expanded { ReturnKey.attach(to: view, action: context.coordinator.returnKey) }
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ view: InputTextView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.input.composer !== composer {
            ImagePaste.attach(to: view, into: composer, showToast: showToast)
        }
        coordinator.input = self
        if expanded && coordinator.reportsPetKeys != reportPetKeys {
            coordinator.reportsPetKeys = reportPetKeys
            if reportPetKeys { ReturnKey.attach(to: view, composer: composer) }
            else { ReturnKey.detachPetInput(from: view, composer: composer) }
        }
        view.prompt.text = expanded ? nil : placeholder
        view.accessibilityLabel = placeholder
        coordinator.render()
        view.prompt.isHidden = expanded || !view.text.isEmpty
        coordinator.scheduleFocusUpdate(for: view)
    }

    static func dismantleUIView(_ view: InputTextView, coordinator: Coordinator) {
        coordinator.detach(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: InputTextView, context: Context) -> CGSize? {
        if expanded {
            guard let w = proposal.width, let h = proposal.height, w.isFinite, h.isFinite else { return nil }
            return CGSize(width: w, height: h)
        }
        return uiView.fittedSize(width: proposal.width)
    }

    func makeCoordinator() -> Coordinator { Coordinator(input: self) }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var input: ComposerInput
        var reportsPetKeys = false
        let returnKey = ReturnKey.Action()
        private var focusUpdateQueued = false
        private weak var view: InputTextView?
        private var rendering = false
        private var editing = false
        private var capture: DraftEditorCapture

        init(input: ComposerInput) {
            self.input = input
            capture = DraftEditorCapture(owner: ObjectIdentifier(input.composer), draft: input.draft)
        }

        func attach(_ view: InputTextView) {
            self.view = view
            input.probe.coordinator = self
            NotificationCenter.default.addObserver(self, selector: #selector(storageChanged(_:)),
                                                   name: NSTextStorage.didProcessEditingNotification,
                                                   object: view.textStorage)
            returnKey.run = { [weak self] in
                guard let self, self.view?.isFirstResponder == true,
                      self.allows(self.input.composer, requireTail: false) else { return }
                self.input.sendOnReturn?()
            }
            render(force: true)
        }

        func detach(_ view: InputTextView) {
            NotificationCenter.default.removeObserver(self)
            if reportsPetKeys { ReturnKey.detachPetInput(from: view, composer: input.composer) }
            if input.probe.coordinator === self { input.probe.coordinator = nil }
            returnKey.run = {}
            view.focusWindowChanged = nil
            view.delegate = nil
            self.view = nil
        }

        func allows(_ composer: ComposerModel, requireTail: Bool) -> Bool {
            guard !rendering, let view, view.window != nil, input.probe.coordinator === self,
                  input.composer === composer else { return false }
            return capture.allowsAction(owner: ObjectIdentifier(composer), current: composer.referenceDraft,
                                        body: view.text, marked: view.markedTextRange != nil,
                                        selection: view.selectedRange, requireTail: requireTail)
        }

        private func refreshTrigger() {
            guard !rendering, !input.expanded, input.probe.coordinator === self else { return }
            let ready = view?.isFirstResponder == true && allows(input.composer, requireTail: true)
            if ready != input.probe.triggerReady { input.probe.triggerReady = ready }
        }

        /// Only the matching model may programmatically replace this field.
        /// Do not interrupt an input method or count our own writes as typing.
        func render(force: Bool = false) {
            let owner = ObjectIdentifier(input.composer)
            guard let view, input.probe.coordinator === self, capture.owner == owner,
                  view.markedTextRange == nil else { return }
            let live = input.composer.referenceDraft
            guard force || !capture.matches(owner: owner, current: live) else { return }
            rendering = true
            defer { rendering = false }
            capture = DraftEditorCapture(owner: owner, draft: live)
            if !view.text.utf8.elementsEqual(live.text.utf8) {
                view.text = live.text
                view.selectedRange = NSRange(location: live.text.utf16.count, length: 0)
                if live.text.isEmpty { view.setContentOffset(.zero, animated: false) }
                view.keepCaretVisible()
            }
            DispatchQueue.main.async { [weak self] in self?.refreshTrigger() }
        }

        @objc private func storageChanged(_ note: Notification) {
            guard !rendering, let view, editing || view.isFirstResponder, input.probe.coordinator === self,
                  let storage = note.object as? NSTextStorage, storage === view.textStorage,
                  storage.editedMask.contains(.editedCharacters) else { return }
            let first = !capture.pending
            capture.record(editedRange: storage.editedRange, changeInLength: storage.changeInLength, after: storage.string)
            // Never modify TextKit from its editing notification. Same-text
            // overwrites still count even if the delegate has no value change.
            if first {
                let revision = capture.draft.revision
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.capture.pending, self.capture.draft.revision == revision else { return }
                    self.commitEdit()
                }
            }
        }

        private func commitEdit() {
            guard !rendering, let view, input.probe.coordinator === self else { return }
            let composer = input.composer
            let owner = ObjectIdentifier(composer)
            guard capture.matches(owner: owner, current: composer.referenceDraft) else {
                // A different app-side revision won the race. Do not write the stale event back.
                DispatchQueue.main.async { [weak self] in self?.render() }
                return
            }
            if let next = capture.commit(owner: owner, current: composer.referenceDraft, after: view.text),
               composer.adoptReferenceDraft(next.draft, at: capture.draft.revision,
                                            needsReview: next.needsReview, userEdit: true) {
                capture = DraftEditorCapture(owner: owner, draft: composer.referenceDraft)
            }
            refreshTrigger()
        }

        func scheduleFocusUpdate(for view: InputTextView) {
            guard view.isFirstResponder != input.focused, !focusUpdateQueued else { return }
            focusUpdateQueued = true
            // Do not change first responder or update a binding inside updateUIView.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                self.focusUpdateQueued = false
                guard let view, self.view === view, self.input.probe.coordinator === self,
                      let window = view.window else { return }
                // Re-read the binding after any native edit or dismissal during the render pass.
                if self.input.focused {
                    if window.isKeyWindow && !view.isFirstResponder { view.becomeFirstResponder() }
                } else if view.isFirstResponder {
                    view.resignFirstResponder()
                }
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            guard view === textView, input.probe.coordinator === self else { return }
            editing = true
            view?.didBeginEditing()
            if !input.focused { input.focused = true }
            view?.keepCaretVisible()
            refreshTrigger()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            guard view === textView, input.probe.coordinator === self else { return }
            if capture.pending { commitEdit() }
            editing = false
            if input.focused { input.focused = false }
            refreshTrigger()
        }

        func textViewDidChange(_ textView: UITextView) {
            guard view === textView, !rendering, editing || textView.isFirstResponder else { return }
            commitEdit()
            textView.invalidateIntrinsicContentSize()
            view?.keepCaretVisible()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard view === textView, !rendering else { return }
            refreshTrigger()
            guard textView.selectedRange.length == 0 else { return }
            view?.keepCaretVisible()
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

/// Converting to plain text is a separate explicit decision, never a Send side effect.
private struct DraftReferenceReview: View {
    let composer: ComposerModel
    let probe: ComposerEditorProbe

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("无法核实草稿中的对话引用，暂不能发送。保留文字后，可用 @ 重新选择对话。")
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("仅保留文字，清除所有对话引用") {
                guard probe.allows(composer) else { return }
                composer.useDraftAsPlainText()
            }
            .accessibilityHint("不会发送消息")
            .frame(minHeight: 44)
        }
        .font(.footnote)
    }
}

/// The full editor uses the same committed edit ranges as the compact field.
/// A whole-value TextEditor binding cannot identify same-text paste or IME edits.
private struct DraftEditor: View {
    let composer: ComposerModel
    let send: () -> Void
    @State private var focused = false
    @State private var probe = ComposerEditorProbe()
    @AppStorage(PetDefaults.enabled) private var deskPetEnabled = PetDefaults.initiallyEnabled
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                QuoteRail(quotes: composer.quotes) { composer.removeQuote(at: $0) }
                    .padding(.horizontal, 17)
                    .padding(.top, composer.quotes.isEmpty ? 0 : 8)
                DraftDeskPet(composer: composer)
                if composer.referenceDraftNeedsReview {
                    DraftReferenceReview(composer: composer, probe: probe).padding(.horizontal, 17)
                }
                ComposerInput(draft: composer.referenceDraft, focused: $focused, placeholder: String(localized: "编辑消息"),
                              composer: composer, probe: probe, showToast: { app.showToast($0) },
                              sendOnReturn: nil, reportPetKeys: deskPetEnabled)
                    .id(ObjectIdentifier(composer))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 12)
            }
                .modifier(DeskPetTouchTracking())
                .background(Palette.background)
                .navigationTitle("编辑消息")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("收起") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("发送") {
                            guard !composer.referenceDraftNeedsReview, probe.allows(composer) else { return }
                            send()
                        }
                        .disabled(composer.nothingToSend || composer.executing || composer.referenceDraftNeedsReview)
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
