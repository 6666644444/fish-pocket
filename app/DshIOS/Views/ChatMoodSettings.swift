import SwiftUI

struct ChatMoodSettings: View {
    @Environment(AppModel.self) private var app
    @State private var selected = UserDefaults.standard.string(forKey: "dsh.chat.mood.selectedSlot") ?? ""
    @State private var draft = ChatPluginSettingsDraft()
    @State private var sessions: [JSON] = []
    @State private var workspaces: [JSON] = []
    @State private var providers: [JSON] = []
    @State private var preview: JSON?
    @State private var confirmingReset = false
    @State private var followedBots: [String: String] = [:]

    private let base = "dsh-feiyu-mood"
    private var slots: [JSON] { draft.values["slots"]?.array ?? [] }
    private var slotIDs: [String] { slots.compactMap { $0["id"].string } }
    private var workspaceMode: Bool { draft.values["模式"]?.string == "workspace" }

    var body: some View {
        List {
            ChatPluginSettingStatus(draft: draft, retry: load)
            if draft.ready {
                overview
                bindings
                judging
                names
                ChatMoodOrnamentControls()
                Section {
                    Button("保存设置") { Task { await save() } }
                        .disabled(draft.busy || (draft.changes.isEmpty && followedBots == app.moodBindings.bots))
                }
                .groupedRow()
            }
        }
        .groupedList()
        .scrollDismissesKeyboard(.interactively)
        .task { if !draft.ready { await load() } }
        .onChange(of: selected) { _, next in
            UserDefaults.standard.set(next, forKey: "dsh.chat.mood.selectedSlot")
        }
        .alert("重置这份心情？", isPresented: $confirmingReset) {
            Button("取消", role: .cancel) {}
            Button("重置", role: .destructive) { Task { await reset() } }
        } message: {
            Text("这份心情的历史会被清空，分数会回到基线。")
        }
    }

    private var overview: some View {
        Section("当前心情") {
            Picker("查看哪一份", selection: $selected) {
                if slots.isEmpty { Text("默认").tag("") }
                ForEach(slotIDs, id: \.self) { id in
                    Text(verbatim: slotTitle(id)).tag(id)
                }
            }
            Button("刷新心情") { Task { await refreshPreview() } }
                .disabled(draft.busy)
            if let preview {
                Text(verbatim: "\(preview["emoji"].string ?? "") \(preview["moodLabel"].string ?? "") \(preview["mood"].int ?? 0)/100")
                if let reason = preview["lastReason"].string, !reason.isEmpty { Text(verbatim: reason) }
                ForEach(preview["dims"].array, id: \.self) { dim in
                    LabeledContent(dim["label"].string ?? "", value: String(dim["value"].int ?? 0))
                }
                if let text = preview["injectPreview"]["text"].string, !text.isEmpty {
                    LabeledContent("心情注入预览") { Text(verbatim: text) }
                }
                if let left = preview["injectQuota"]["left"].int {
                    LabeledContent("今天还可告诉它的次数", value: String(left))
                }
                NavigationLink("完整时间线") {
                    ChatMoodHistory(entries: preview["timeline"].array)
                }
                Button("重置这份心情", role: .destructive) { confirmingReset = true }
                    .disabled(draft.busy)
            }
        }
        .groupedRow()
        .task(id: selected) { if draft.ready && !draft.busy { await refreshPreview() } }
    }

    private var bindings: some View {
        Section("心情绑定") {
            Picker("绑定方式", selection: draft.string("模式", default: "session")) {
                Text("会话").tag("session")
                Text("工作区").tag("workspace")
            }
            ForEach(slotIDs, id: \.self) { id in
                NavigationLink {
                    ChatMoodSlotEditor(
                        slot: slotBinding(id), following: followBinding(id), otherFollowedBots: Set(
                            followedBots.filter { $0.key != id }.map(\.value)
                        ), workspaceMode: workspaceMode, sessions: sessions,
                        workspaces: workspaces, bots: app.botTeam.bots
                    )
                } label: {
                    Text(verbatim: slotTitle(id))
                }
            }
            Button("添加一份心情") { addSlot() }.disabled(draft.busy || slots.count >= 6)
            if slots.count > 1 {
                Button("移除选中的绑定", role: .destructive) {
                    draft.values["slots"] = .array(slots.filter { $0["id"].string != selected })
                    followedBots.removeValue(forKey: selected)
                    selected = slots.first?["id"].string ?? ""
                }
                .disabled(draft.busy || selected.isEmpty)
            }
        }
        .groupedRow()
    }

    private var judging: some View {
        Section("判断与注入") {
            Toggle("每轮判断心情", isOn: draft.flag("autoJudge", default: true))
            Picker("判断服务", selection: Binding(get: {
                draft.values["judgeProvider"]?.string ?? ""
            }, set: { value in
                draft.values["judgeProvider"] = .string(value)
                draft.values["judgeModel"] = draft.original["judgeProvider"]?.string == value ? draft.original["judgeModel"] : ""
            })) {
                Text("跟随当前会话").tag("")
                ForEach(providers, id: \.self) { provider in
                    Text(verbatim: title(provider, key: "name")).tag(provider["id"].string ?? "")
                }
                savedChoice(draft.values["judgeProvider"]?.string, in: providers)
            }
            Picker("判断模型", selection: draft.string("judgeModel")) {
                Text("默认模型").tag("")
                ForEach(models, id: \.self) { model in
                    Text(verbatim: title(model, key: "name")).tag(model["id"].string ?? "")
                }
                savedChoice(draft.values["judgeModel"]?.string, in: models)
            }
            .disabled((draft.values["judgeProvider"]?.string ?? "").isEmpty)
            Picker("如何告诉它心情", selection: draft.string("injectMode", default: "event")) {
                Text("只记录").tag("off")
                Text("只说心情").tag("label")
                Text("说心情和那件事").tag("event")
            }
            step("可信度门槛", "injectConfidence", 60, 0...100)
            step("基线心情", "moodBase", 70, 30...100)
            step("心情下限", "moodFloor", 0, 0...100)
            step("情绪半衰期（小时）", "decayHalfHours", 12, 1...168)
            step("心情变化门槛", "sigMood", 3, 1...30)
            step("单项情绪变化门槛", "sigDim", 5, 1...100)
            step("每日注入次数", "injectPerDay", 6, 0...50)
        }
        .groupedRow()
    }

    private var names: some View {
        Section("默认称呼") {
            TextField("伙伴名", text: draft.string("selfName"))
            TextField("用户称呼", text: draft.string("ownerName"))
            TextField("伙伴自称", text: draft.string("selfPronoun"))
            TextField("伙伴别名（逗号分隔）", text: draft.string("selfAliases"))
            TextField("用户别名（逗号分隔）", text: draft.string("ownerAliases"))
        }
        .groupedRow()
    }

    private var models: [JSON] {
        providers.first { $0["id"] == draft.values["judgeProvider"] }?["models"].array ?? []
    }

    private func slotTitle(_ id: String) -> String {
        let row = slotBinding(id).wrappedValue
        if let botId = followedBots[id], let bot = app.botTeam.bot(botId), !bot.name.isEmpty {
            let saved = row["label"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if saved.isEmpty || MoodBotBindings.shouldAutoSyncName(saved, previousBotName: app.moodBindings.lastKnownBotName(for: botId)) {
                return bot.name
            }
            return saved
        }
        return title(row)
    }

    private func title(_ row: JSON, key: String = "label") -> String {
        if let name = row[key].string, !name.isEmpty { return name }
        return row["id"].string ?? String(localized: "默认")
    }

    @ViewBuilder
    private func savedChoice(_ id: String?, in choices: [JSON]) -> some View {
        if let id, !id.isEmpty, !choices.contains(where: { $0["id"].string == id }) {
            Text(verbatim: id).tag(id)
        }
    }

    private func step(_ title: LocalizedStringKey, _ key: String, _ fallback: Int, _ range: ClosedRange<Int>) -> some View {
        let value = draft.number(key, default: fallback)
        return Stepper(value: value, in: range) { LabeledContent(title) { Text(value.wrappedValue, format: .number) } }
    }

    private func slotBinding(_ id: String) -> Binding<JSON> {
        Binding(get: { slots.first { $0["id"].string == id } ?? .null }, set: { change in
            draft.values["slots"] = .array(slots.map { $0["id"].string == id ? change : $0 })
        })
    }

    private func followBinding(_ id: String) -> Binding<String> {
        Binding(get: { followedBots[id] ?? "" }, set: { next in
            let old = followedBots[id]
            let oldBot = old.flatMap { app.botTeam.bot($0) }
            let binding = slotBinding(id)
            var slot = binding.wrappedValue.object
            var mutated = false
            if let old, old != next, let bot = oldBot {
                let owned = Set(bot.chatSessions.map(MoodBotBindings.sessionKey))
                slot["sessions"] = .array((slot["sessions"]?.array ?? []).filter {
                    !owned.contains(MoodBotBindings.sessionKey($0.string ?? ""))
                })
                mutated = true
            }
            if !next.isEmpty, let nextBot = app.botTeam.bot(next), !nextBot.name.isEmpty {
                let prevName = oldBot?.name ?? old.flatMap { app.moodBindings.lastKnownBotName(for: $0) }
                if MoodBotBindings.shouldAutoSyncName(slot["label"]?.string ?? "", previousBotName: prevName) {
                    slot["label"] = .string(nextBot.name)
                    mutated = true
                }
                if MoodBotBindings.shouldAutoSyncName(slot["selfName"]?.string ?? "", previousBotName: prevName) {
                    slot["selfName"] = .string(nextBot.name)
                    mutated = true
                }
            }
            if mutated { binding.wrappedValue = .object(slot) }
            followedBots[id] = next.isEmpty ? nil : next
        })
    }

    private func addSlot() {
        let id = UUID().uuidString.lowercased()
        let label = String(localized: "心情 \(slots.count + 1)")
        draft.values["slots"] = .array(slots + [["id": .string(id), "label": .string(label), "sessions": []]])
        selected = id
    }

    private func load() async {
        await draft.perform {
            let client = app.client
            let config = try await client.chatPluginRequest(base + "/config")
            async let sessionList = client.chatPluginRequest(base + "/sessions")
            async let workspaceList = client.chatPluginRequest(base + "/workspaces")
            async let modelList = client.chatPluginRequest(base + "/models")
            async let botList: Void = app.botTeam.refreshState()
            let (availableSessions, availableWorkspaces, availableModels) = try await (sessionList, workspaceList, modelList)
            sessions = availableSessions["sessions"].array
            workspaces = availableWorkspaces["workspaces"].array
            providers = availableModels["providers"].array
            await botList
            draft.replace(with: config["config"])
            followedBots = app.moodBindings.bots
            if !slotIDs.contains(selected) { selected = slotIDs.first ?? "" }
            preview = try await readPreview(selected)
        }
    }

    private func readPreview(_ key: String) async throws -> JSON? {
        guard draft.original["slots"]?.array.contains(where: { $0["id"].string == key }) == true else { return nil }
        let snapshot = try await app.client.chatPluginRequest(base + "/state", query: [.init(name: "key", value: key)])
        return snapshot["key"].string == key ? snapshot : nil
    }

    private func refreshPreview() async {
        let key = selected
        await draft.perform {
            let state = try await readPreview(key)
            if selected == key && !Task.isCancelled { preview = state }
        }
    }

    private func save() async {
        await draft.perform {
            let config = try await app.moodBindings.apply(
                draft.changes, following: followedBots, bots: app.botTeam.bots, engine: app.client
            )
            draft.replace(with: config)
            preview = try await readPreview(selected)
        }
    }

    private func reset() async {
        await draft.perform {
            guard let key = preview?["key"].string, key == selected else { return }
            _ = try await app.client.chatPluginRequest(base + "/reset", body: ["key": .string(key)])
            preview = try await readPreview(key)
        }
    }
}

private struct ChatMoodSlotEditor: View {
    @Binding var slot: JSON
    @Binding var following: String
    let otherFollowedBots: Set<String>
    let workspaceMode: Bool
    let sessions: [JSON]
    let workspaces: [JSON]
    let bots: [BotInfo]

    private var sessionIDs: [String] { slot["sessions"].array.compactMap(\.string) }

    var body: some View {
        List {
            Section("这份心情") {
                TextField("名称", text: field("label"))
                TextField("伙伴名", text: field("selfName"))
                TextField("用户称呼", text: field("ownerName"))
            }
            .groupedRow()
            if workspaceMode {
                Section {
                    Picker("工作区", selection: field("工作区")) {
                        Text("未选择").tag("")
                        ForEach(workspaces, id: \.self) { row in
                            Text(verbatim: row["label"].string ?? row["name"].string ?? "").tag(row["name"].string ?? "")
                        }
                        if let value = slot["工作区"].string, !value.isEmpty, !workspaces.contains(where: { $0["name"].string == value }) {
                            Text(verbatim: value).tag(value)
                        }
                    }
                }
                .groupedRow()
            } else {
                Section {
                    Picker("跟随 Bot 私聊", selection: $following) {
                        Text("不自动跟随").tag("")
                        ForEach(bots.filter { !otherFollowedBots.contains($0.id) }) { bot in
                            Text(verbatim: bot.name).tag(bot.id)
                        }
                        if !following.isEmpty && !bots.contains(where: { $0.id == following }) {
                            Text(verbatim: following).tag(following)
                        }
                    }
                }
                .groupedRow()
                Section("绑定的会话") {
                    ForEach(sessionIDs, id: \.self) { id in
                        LabeledContent {
                            Button(role: .destructive) { assignSessions(sessionIDs.filter { $0 != id }) } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("移除会话")
                        } label: {
                            Text(verbatim: sessions.first { $0["id"].string == id }?["title"].string ?? id)
                        }
                    }
                    NavigationLink("添加会话") {
                        List(sessions, id: \.self) { session in
                            if let id = session["id"].string {
                                Toggle(isOn: Binding(get: { sessionIDs.contains(id) }, set: { enabled in
                                    assignSessions(enabled ? sessionIDs + [id] : sessionIDs.filter { $0 != id })
                                })) {
                                    Text(verbatim: session["title"].string ?? id)
                                }
                            }
                        }
                        .groupedList()
                        .navigationTitle("添加会话")
                    }
                }
                .groupedRow()
            }
        }
        .groupedList()
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("心情绑定")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func field(_ key: String) -> Binding<String> {
        Binding(get: { slot[key].string ?? "" }, set: { value in
            var updated = slot.object
            updated[key] = .string(value)
            slot = .object(updated)
        })
    }

    private func assignSessions(_ ids: [String]) {
        var updated = slot.object
        updated["sessions"] = .array(ids.map(JSON.string))
        slot = .object(updated)
    }
}

/// Isolated ornament preferences so background `UserDefaults` writes never rebuild `ChatMoodSettings`'s
/// `List` mid-scroll, and using a `Stepper` instead of an inline `Slider` avoids vertical-drag lockups.
private struct ChatMoodOrnamentControls: View {
    @AppStorage("dsh.chat.mood.ornamentVisible") private var ornamentVisible = true
    @AppStorage("dsh.chat.mood.ornamentScale") private var ornamentScale = 1.0
    @AppStorage("dsh.chat.mood.ornamentCompact") private var ornamentCompact = false
    @AppStorage("dsh.chat.mood.ornamentX") private var ornamentX = 0.0
    @AppStorage("dsh.chat.mood.ornamentY") private var ornamentY = 0.0

    var body: some View {
        Section("挂饰") {
            Toggle("在 Bot 私聊显示挂饰", isOn: $ornamentVisible)
            Toggle("使用小挂饰", isOn: $ornamentCompact)
            Stepper(value: $ornamentScale, in: 0.6...1.6, step: 0.05) {
                LabeledContent("挂饰大小", value: ornamentScale.formatted(.percent))
            }
            Button("恢复默认挂饰") {
                ornamentScale = 1
                ornamentCompact = false
                ornamentX = 0
                ornamentY = 0
            }
        }
        .groupedRow()
    }
}

private struct ChatMoodHistory: View {
    let entries: [JSON]

    var body: some View {
        List {
            ForEach(Array(entries.reversed().enumerated()), id: \.offset) { entry in
                LabeledContent {
                    Text("\(entry.element["mood"].int ?? 0)/100")
                } label: {
                    if let timestamp = entry.element["at"].double {
                        Text(Date(timeIntervalSince1970: timestamp / 1_000), format: .dateTime)
                    }
                    if let reason = entry.element["reason"].string { Text(verbatim: reason) }
                }
            }
            if entries.isEmpty { Text("还没有心情记录") }
        }
        .groupedList()
        .navigationTitle("完整时间线")
        .navigationBarTitleDisplayMode(.inline)
    }
}
