import SafariServices
import SwiftUI

/// Settings: only what people come here for (插件, 自动化, 后台保活 (`KeepAliveSection`), 小组件), then
/// the rarely touched 外观, App 图标 and 语言. The accounts, models, voice, 生图 and the default
/// access mode are 模型设置, a page of their own (`ModelSettingsPage`). Developer pages sit behind 高级, versions and
/// engine status behind 关于, and 已归档会话 on its own below them. 本机能力 (under 连接器) and 远程控制 are on the 探索 tab (in the sidebar on an iPad before iOS 18), not here.
/// 分享 Fish Pocket and Apple Watch open the list and the rating, website, feedback and community
/// links close it (`SupportLink`) only on an iPad before iOS 18: elsewhere they are on the 探索 tab.
/// The engine card shows here only while the engine is not running. Every page reads the shared
/// settings mirror, so a write anywhere shows everywhere.
struct SettingsView: View {
    /// A page of the 探索 tab, pushed from its top row, rather than a sheet: that tab's navigation
    /// stack and back button, no ✕. The stack sets the settings look for it (`ExploreTabView`).
    var pushed = false

    var body: some View {
        if pushed { SettingsList(pushed: true) } else { SettingsSheet() }
    }
}

extension SettingsView {
    /// A permission preset in the words the app uses everywhere (`{value, name}`).
    static func permissionName(_ option: JSON) -> String {
        switch option["value"].string {
        case "read-only": String(localized: "仅可查看")
        case "workspace-write": String(localized: "工作区内修改")
        case "danger-full-access": String(localized: "完全权限")
        case "auto": String(localized: "自动审查")
        default: localized(option["name"]) ?? option["value"].string ?? ""
        }
    }
}

/// 设置 as a sheet, with its ✕. `dismiss` is read here, outside the stack, and not by the list:
/// the list pushes further, and a pushed page that reads it and pushes on freezes the app before
/// iOS 26 (see `dismisses(when:)`). Pushed from the 探索 tab the list is such a page: there
/// 插件 and 自动化 never opened and the app had to be killed.
private struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack { SettingsList(pushed: false).closeButton(dismiss) }
            // 设置 and every page pushed or presented from it: the system's lists, not the monochrome ones.
            .settingsStyle()
    }
}

private struct SettingsList: View {
    @Environment(AppModel.self) private var app
    @EnvironmentObject private var engine: NodeEngine
    @Environment(\.openSession) private var openSession
    @State private var engineVersion: String?
    @State private var languageChoice = AppLanguage.chosen ?? "system"
    @State private var languageChanged = false
    @AppStorage(WidgetSnapshotWriter.showTitlesKey) private var widgetTitles = true
    /// Pushed from the 探索 tab rather than the root of the sheet (`SettingsView.pushed`).
    let pushed: Bool

    private var mirror: SettingsMirror { app.settings }

    private var engineRunning: Bool {
        if case .running = engine.phase { return true }
        return false
    }

    var body: some View {
        List {
            if !engineRunning {
                Section { EngineCard() }
            }

            Section {
                NavigationLink { SchedulesView(openSession: openSession.map { open in { open($0) } }) } label: {
                    row("自动化", "clock.arrow.2.circlepath", app.scheduleCount.map { String(localized: "\($0) 个") } ?? "")
                }
            }

            // On an iPad before iOS 18 (no 探索 tab), keep Learning reachable from the settings sheet.
            if !pushed {
                Section {
                    NavigationLink { LearningHomePage() } label: { row("学习", "graduationcap") }
                }
            }

            KeepAliveSection()

            if engineRunning {
                Section {
                    IntelligentLayoutPreferenceRow()
                } footer: {
                    Text("开启后，本机会话允许模型按需插入图表、表格和交互卡片。关闭后，新一轮不再添加生成指引；已有卡片仍可查看。")
                }
            }

            Section {
                Toggle(isOn: $widgetTitles) { Label("显示会话标题", systemImage: "eye") }
            } header: {
                Text("小组件")
            } footer: {
                Text("关掉后，主屏幕和锁屏小组件只显示数量和状态。设备锁定时，标题总会被打码。")
            }
            .onChange(of: widgetTitles) { WidgetSnapshotWriter.shared.refresh() }

            Section {
                if let theme = mirror.namespace("ui-theme") {
                    Picker(selection: Binding(get: { theme["value"]["preference"].string ?? "system" }, set: { value in
                        Task { await write("ui-theme", ["preference"], .string(value)) }
                    })) {
                        Text("跟随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    } label: {
                        Label("外观", systemImage: "circle.lefthalf.filled")
                    }
                    .pickerValueTint()
                }
                if AppIconChoice.available {
                    NavigationLink { AppIconPage() } label: { AppIconRow() }
                }
                // iOS shows the per-app language in its Settings only to readers with several system
                // languages; this picker writes the same preference, applied at the next launch.
                Picker(selection: $languageChoice) {
                    Text("跟随系统").tag("system")
                    ForEach(AppLanguage.choices, id: \.code) { Text(verbatim: $0.name).tag($0.code) }
                } label: {
                    Label("语言", systemImage: "globe")
                }
                .pickerValueTint()
                .onChange(of: languageChoice) { _, value in
                    AppLanguage.chosen = value == "system" ? nil : value
                    languageChanged = true
                }
            }

            Section {
                NavigationLink { AdvancedSettingsPage() } label: { row("高级", "wrench.and.screwdriver") }
                NavigationLink { AboutPage(engineVersion: engineVersion) } label: { row("关于", "info.circle", aboutValue) }
            }

            // What the app keeps, and the sessions taken out of the list: both are about the data
            // on this phone rather than about running the agent.
            Section {
                NavigationLink { StoragePage() } label: { row("存储空间", "internaldrive") }
                NavigationLink { MigrationPage() } label: {
                    row("全量数据备份与恢复", "externaldrive.badge.timemachine",
                        MigrationManager.shared.needsFolder ? String(localized: "重新选择文件夹") : "")
                }
                NavigationLink { DrawerView.archive() } label: {
                    let count = DrawerView.archivedCount(app)
                    row("已归档会话", "archivebox", count > 0 ? "\(count)" : "")
                }
                NavigationLink { DataExportPage() } label: { row("导出 Bot", "square.and.arrow.up") }
            }

            // On the 探索 tab when there is one; an iPad before iOS 18 has 设置 as a sheet and no such tab.
            if !pushed { SupportLinksSection() }

        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(pushed ? .inline : .large)
        .alert("重启 App 后生效", isPresented: $languageChanged) {
            Button("好", role: .cancel) {}
        } message: {
            Text("退出 Fish 再重新打开，界面就会换成新的语言。")
        }
        .followSettings()
        .task { await load() }
    }

    private var aboutValue: String {
        if case .available = UpdateChecker.shared.status { return String(localized: "有新版本") }
        return ""
    }

    private func row(_ title: LocalizedStringKey, _ icon: String, _ value: String = "") -> some View {
        LabeledContent {
            Text(value).lineLimit(1)
        } label: {
            Label(title, systemImage: icon)
        }
    }

    private func load() async {
        if let value = try? await app.client.call("pluginManager/listBundles") {
            let bundles = value.array
            engineVersion = bundles.first { $0["name"].string == "@deepseek-ai/dsh-base" }?["version"].string
        }
    }

    private func write(_ ns: String, _ path: [String], _ value: JSON) async {
        do {
            try await mirror.set(ns, path, value)
            if ns == "ui-theme" { await app.reloadTheme() }
        } catch {
            Haptics.error()
            app.showToast(describeFailure(error), duration: 5)
        }
    }
}

private struct IntelligentLayoutPreferenceRow: View {
    @Environment(AppModel.self) private var app
    @State private var value: Bool?
    @State private var saving = false
    @State private var loadFailed = false

    var body: some View {
        Group {
            if value != nil {
                Toggle(isOn: Binding(get: { value ?? false }, set: { enabled in
                    guard !saving else { return }
                    saving = true
                    Task { await save(enabled) }
                })) {
                    Label("智能排版（试用）", systemImage: "rectangle.3.group")
                }
                .disabled(saving)
            } else if loadFailed {
                Button("重试读取智能排版设置") { Task { await load() } }
            } else {
                Label("正在读取智能排版设置", systemImage: "rectangle.3.group")
                    .foregroundStyle(.secondary)
            }
        }
        .task { if value == nil { await load() } }
    }

    private func load() async {
        do {
            let result = try await LearningClient(engine: app.client).call("chatPlugins.preferences.get", as: JSON.self)
            // An absent value is a protocol failure. Treating it as `false` makes
            // an old or partial engine response look like an explicit opt-out and
            // silently hides the user's presentation preference.
            guard let confirmed = result["intelligentLayout"].bool else {
                value = nil
                loadFailed = true
                return
            }
            value = confirmed
            loadFailed = false
        } catch {
            loadFailed = !Task.isCancelled
        }
    }

    private func save(_ enabled: Bool) async {
        defer { saving = false }
        do {
            let result = try await LearningClient(engine: app.client).call(
                "chatPlugins.preferences.set", ["key": "intelligentLayout", "enabled": .bool(enabled)], as: JSON.self
            )
            if let confirmed = result["intelligentLayout"].bool {
                value = confirmed
            } else {
                app.showToast(String(localized: "引擎未确认智能排版设置"), tone: .warning)
            }
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

/// 设置 → 高级: the pages for people who look under the hood.
private struct AdvancedSettingsPage: View {
    @Environment(AppModel.self) private var app
    @EnvironmentObject private var engine: NodeEngine
    @State private var showWeb = false
    @State private var showCordis = false

    var body: some View {
        List {
            Section {
                NavigationLink("内置插件") { PluginInventoryPage() }
                if !app.cordis.rows.isEmpty {
                    Button("Cordis 插件") { showCordis = true }
                }
                NavigationLink("Agent 预设") { AgentPresetsPage() }
                NavigationLink("全部设置") { AllSettingsPage() }
            }

            Section {
                if app.settings.hasDocument {
                    NavigationLink("配置文件") { ConfigDocumentView() }
                }
                NavigationLink("引擎日志") { EngineLogView(file: engine.logFile) }
                NavigationLink("文件检查点") { WorkspaceCheckpointPage() }
                NavigationLink("模型用量观测") { FreeHandObservationPage() }
                Button("网页版") { showWeb = true }
            } footer: {
                Text("网页版用于只有网页界面的插件，设置与这里共用同一份配置。")
            }
        }
        .sheet(isPresented: $showCordis) { CordisPanelView(currentSession: nil) }
        .navigationTitle("高级")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $showWeb) { WebFallbackView() }
    }
}

/// 设置 → 关于: the way to a newer version, or a manual check for one.
private struct UpdateRow: View {
    @Environment(\.openURL) private var openURL
    private let checker = UpdateChecker.shared

    var body: some View {
        switch checker.status {
        case .available(let update):
            Button("更新到 \(update.version)") { openURL(update.url) }
        case .checking:
            LabeledContent("检查更新") { ProgressView() }
        case .idle, .upToDate, .failed:
            Button { Task { await checker.check() } } label: {
                LabeledContent("检查更新", value: note)
            }
        }
    }

    private var note: String {
        switch checker.status {
        case .upToDate: String(localized: "已是最新版本")
        case .failed: String(localized: "检查失败")
        default: ""
        }
    }
}

/// 设置 → 关于: versions, storage and how the engine is doing.
private struct AboutPage: View {
    @Environment(AppModel.self) private var app
    @EnvironmentObject private var engine: NodeEngine
    let engineVersion: String?

    var body: some View {
        List {
            Section { EngineCard() }
            Section {
                Link(destination: AppLinks.harness) {
                    LabeledContent("引擎", value: "DeepSeek Harness")
                }
                .foregroundStyle(Palette.ink)
                if let engineVersion { LabeledContent("引擎版本", value: engineVersion) }
                if let bot = app.botTeam.installedPackage {
                    Link(destination: BotModel.projectURL) {
                        LabeledContent("Bot 插件", value: "DS Bot \(bot.version ?? "")")
                    }
                    .foregroundStyle(Palette.ink)
                }
                LabeledContent("App 版本", value: Self.appVersion)
                if let release = WhatsNew.current {
                    NavigationLink("新功能") { WhatsNewPage(release: release) }
                }
                UpdateRow()
                LabeledContent("系统", value: ProcessInfo.processInfo.operatingSystemVersionString)
            } footer: {
                if app.botTeam.installedPackage != nil {
                    Text("Bot 功能的后台是开源项目 DS Bot（Apache-2.0），感谢 Fei2411 和社区贡献者。")
                }
            }
            Section {
                LabeledContent("连接状态", value: app.connected ? String(localized: "已连接") : String(localized: "重新连接中"))
            }
        }
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

}

/// 全部设置: every settings namespace, by topic.
private struct AllSettingsPage: View {
    @Environment(AppModel.self) private var app

    private var mirror: SettingsMirror { app.settings }

    var body: some View {
        List {
            Section {
                ForEach(grouped, id: \.title) { group in
                    NavigationLink(group.title) {
                        List {
                            Section {
                                ForEach(group.items, id: \.self) { ns in
                                    let name = ns["ns"].string ?? ""
                                    let title = namespaceTitle(name, app)
                                    NavigationLink(title) { NamespaceFormView(title: title, ns: name) }
                                }
                            }
                        }
                        .navigationTitle(group.title)
                    }
                }
            } footer: {
                Text("这些设置和网页版、桌面版共用同一份配置。")
            }
        }
        .navigationTitle("全部设置")
        .navigationBarTitleDisplayMode(.inline)
        // The plugin titles the rows of unnamed namespaces fall back to.
        .task(id: app.revision("plugin-manager/changed")) { await app.plugins.refresh(revision: app.revision("plugin-manager/changed")) }
    }

    private var grouped: [(title: String, items: [JSON])] {
        let groups: [(String, (String) -> Bool)] = [
            (String(localized: "通用"), { ["ui-settings-general", "locale", "ui-theme", "ui-conversation", "ui-chat", "permission", "ui-settings", "ui-settings-account"].contains($0) }),
            (String(localized: "模型"), { $0.hasPrefix("llm-") || $0.contains("model") }),
            (String(localized: "智能体与工具"), { ["agent-loop", "subagent", "bash-sandbox", "web", "agent-preset-registry", "session-log-deepseek"].contains($0) || $0.hasPrefix("web-") }),
        ]
        // The default model has no form of its own, as on the web: picking a model in a
        // session saves it, so a typed-in provider or model id never reaches it.
        var used: Set<String> = ["agent-default-model"]
        var result: [(String, [JSON])] = []
        for (title, match) in groups {
            let items = mirror.namespaces.filter { match($0["ns"].string ?? "") && !used.contains($0["ns"].string ?? "") }
            items.forEach { used.insert($0["ns"].string ?? "") }
            if !items.isEmpty { result.append((title, items)) }
        }
        let rest = mirror.namespaces.filter { !used.contains($0["ns"].string ?? "") }
        if !rest.isEmpty { result.append((String(localized: "插件"), rest)) }
        return result
    }
}

/// What a settings namespace reads as: its known name, the plugin that owns it, its schema's
/// short description, and last its key humanized; the raw namespace never shows.
@MainActor
func namespaceTitle(_ ns: String, _ app: AppModel) -> String {
    let names = [
        "ui-settings-general": String(localized: "通用"), "ui-settings": String(localized: "代码工具"), "ui-settings-account": String(localized: "账号"),
        "locale": String(localized: "语言"), "ui-theme": String(localized: "外观"), "ui-conversation": String(localized: "对话"), "ui-chat": String(localized: "输入框"),
        "permission": String(localized: "权限"), "agent-default-model": String(localized: "默认模型"), "agent-loop": String(localized: "Agent 循环"),
        "subagent": String(localized: "子智能体"), "subagent-model-selection-settings": String(localized: "子智能体模型"),
        "bash-sandbox": String(localized: "终端"), "web": String(localized: "网页工具"), "agent-preset-registry": String(localized: "Agent 预设"),
        "llm-deepseek": String(localized: "DeepSeek API"), "llm-deepseek-account": String(localized: "DeepSeek 账号模型"), "llm-pi-ai": String(localized: "其他模型服务"),
        "web-search-deepseek": String(localized: "DeepSeek 搜索"), "web-deepseek-api": String(localized: "DeepSeek 搜索 API"),
    ]
    if let name = names[ns] { return name }
    let owner = app.plugins.packages.first { package in
        package.name == ns || package.name.components(separatedBy: "/").last == ns || package.rows.contains { $0.entryId == ns || $0.rowId == ns }
    }
    if let owner { return owner.title }
    if let root = app.settings.graph(ns)?.root, let text = schemaText(root.meta["description"]), text.count <= 20, !text.contains("\n") { return text }
    return humanize(ns.replacingOccurrences(of: #"^(dsh-|ui-settings-|ui-)"#, with: "", options: .regularExpression))
}

/// Web pages in an in-app Safari, presented from UIKit over whatever is on
/// screen. Not a SwiftUI sheet: Safari's Done dismisses the controller itself,
/// and a sheet binding reset after that dismisses the sheet underneath instead.
@MainActor
enum InAppSafari {
    private final class Delegate: NSObject, SFSafariViewControllerDelegate {
        let onFinish: (() -> Void)?
        init(onFinish: (() -> Void)?) { self.onFinish = onFinish }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            MainActor.assumeIsolated {
                InAppSafari.delegates[ObjectIdentifier(controller)] = nil
                onFinish?()
            }
        }
    }

    /// The controller's delegate is weak; keep each one until its page closes.
    private static var delegates: [ObjectIdentifier: Delegate] = [:]

    /// Open `url`; `onFinish` runs when the user closes it with Done.
    @discardableResult
    static func open(_ url: URL, onFinish: (() -> Void)? = nil) -> SFSafariViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard var top = scene?.keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        let controller = SFSafariViewController(url: url)
        // A card, as a SwiftUI sheet would be: what is under it stays on screen.
        controller.modalPresentationStyle = .pageSheet
        let delegate = Delegate(onFinish: onFinish)
        delegates[ObjectIdentifier(controller)] = delegate
        controller.delegate = delegate
        top.present(controller, animated: true)
        return controller
    }

    /// Close a page from code (sign-in settled); no `onFinish` for it.
    static func close(_ controller: SFSafariViewController?) {
        guard let controller else { return }
        delegates[ObjectIdentifier(controller)] = nil
        if controller.presentingViewController != nil, !controller.isBeingDismissed { controller.dismiss(animated: true) }
    }
}

/// Status dot, uptime and memory of the in-process engine.
private struct EngineCard: View {
    @EnvironmentObject private var engine: NodeEngine

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            HStack(spacing: 14) {
                if case .running = engine.phase { StatusDot(state: .running, size: 8, halo: true) }
                else { Circle().fill(Palette.faint).frame(width: 8, height: 8) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.semibold))
                    Text(detail(now: context.date)).font(.footnote).foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var title: String {
        switch engine.phase {
        case .starting: String(localized: "引擎启动中")
        case .running: String(localized: "引擎运行中")
        case .exited(let code): String(localized: "引擎已退出（\(code)）")
        case .unsupported: String(localized: "这台设备运行不了引擎")
        }
    }

    private func detail(now: Date) -> String {
        var parts: [String] = []
        if case .running = engine.phase, let since = engine.runningSince {
            let uptime = Duration.seconds(max(60, now.timeIntervalSince(since)))
            parts.append(String(localized: "已运行 \(uptime.formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 2)))"))
        }
        if let memory = Self.memoryFootprint() {
            parts.append(String(localized: "内存 \(ByteCountFormatter.string(fromByteCount: Int64(memory), countStyle: .memory))"))
        }
        return parts.joined(separator: " · ")
    }

    /// The app's physical footprint: Node runs in this process.
    private static func memoryFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }
}

/// The tail of the engine's console log.
private struct EngineLogView: View {
    let file: URL
    @State private var text = ""

    var body: some View {
        ScrollView {
            Text(text.isEmpty ? String(localized: "（日志为空）") : text)
                .font(.caption2.monospaced())
                .foregroundStyle(Palette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
        .defaultScrollAnchor(.bottom)
        .background(Palette.grouped)
        .safeAreaInset(edge: .top, spacing: 0) {
            LogPrivacyNote()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
        }
        .navigationTitle("引擎日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { load() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("刷新")
                Button { presentShareSheet([file]) } label: { Label("分享", systemImage: "square.and.arrow.up") }
            }
        }
        .onAppear { load() }
    }

    private func load() {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 96_000 ? size - 96_000 : 0)
        text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
    }
}

/// The way into 「分享 Fish Pocket」 at the top of 设置: the app's icon, so it reads as the app itself.
private struct ShareAppRow: View {
    var body: some View {
        HStack(spacing: 12) {
            AppIconMark(size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("分享 Fish Pocket")
                Text("海报、二维码或链接").font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

/// The rating, website, feedback and community links that close the 探索 tab, drawn there as its
/// other rows are (`ExploreTabView`), and 设置 in the system's look on an iPad before iOS 18,
/// which has no such tab (`SupportLinksSection`). Each opens in the browser.
struct SupportLink: Identifiable {
    let title: LocalizedStringKey
    let symbol: String
    let glyph: ExploreGlyph.Kind
    /// What it says on the right in 设置.
    let value: String
    /// The line under the name on the 探索 tab.
    let detail: Text
    let url: URL
    /// The App Store page: opening it settles the rating ask (`SupportPrompt`).
    var rates = false

    var id: URL { url }

    static var all: [SupportLink] {
        return [
            // This branch is for personal use (DECISIONS.md D30): no App Store rating or website rows,
            // and the open-source repository is listed so the origin stays visible.
            SupportLink(title: "开源仓库", symbol: "chevron.left.forwardslash.chevron.right", glyph: .site,
                        value: UpdateChecker.repository, detail: Text(verbatim: UpdateChecker.repository), url: AppLinks.repository),
            SupportLink(title: "问题反馈", symbol: "exclamationmark.bubble", glyph: .feedback, value: "GitHub Issues",
                        detail: Text("在 GitHub Issues 提问题和建议"), url: AppLinks.repository.appending(path: "issues")),
            // The site's picture is swapped in place when the 7-day code expires: always the current one.
            SupportLink(title: "微信交流群", symbol: "bubble.left.and.bubble.right", glyph: .wechat,
                        value: String(localized: "扫码加群"), detail: Text("扫码加群"), url: AppLinks.wechatGroupCode),
            SupportLink(title: "Discord 社区", symbol: "person.2.circle", glyph: .discord, value: "discord.gg",
                        detail: Text(verbatim: "discord.gg"), url: AppLinks.discord),
            SupportLink(title: "关注我们", symbol: "at", glyph: .follow, value: "imsai.cc",
                        detail: Text(verbatim: "imsai.cc"), url: URL(string: "https://imsai.cc")!),
        ]
    }

    static let footer = Text("本分支基于 Fish Pocket 和 DeepTutor 两大开源项目，只供 CDW 个人使用。")
}

extension View {
    /// Opening the App Store page from a rating link settles the rating ask.
    @ViewBuilder func settlesRating(_ rates: Bool) -> some View {
        if rates {
            environment(\.openURL, OpenURLAction { _ in SupportPrompt.settle(); return .systemAction })
        } else {
            self
        }
    }
}

/// `SupportLink`s in 设置 on an iPad before iOS 18; the arrow says each leaves the app.
/// This branch shows no links there, only where it comes from (DECISIONS.md D37).
struct SupportLinksSection: View {
    var body: some View {
        Section {
            EmptyView()
        } footer: {
            SupportLink.footer
        }
    }
}
