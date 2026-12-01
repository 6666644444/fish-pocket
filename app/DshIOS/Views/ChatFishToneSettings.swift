import SwiftUI

struct ChatFishToneSettings: View {
    @Environment(AppModel.self) private var app
    @State private var draft = ChatPluginSettingsDraft()
    @State private var input = ""
    @State private var result: JSON?
    @State private var originalTone = false
    @State private var savingOriginalTone = false

    var body: some View {
        List {
            ChatPluginSettingStatus(draft: draft, retry: load)
            if draft.ready {
                preview
                settings.disabled(draft.busy)
                Section {
                    NavigationLink("选择生效的 Bot 和群聊") { FishToneChats() }
                }
                .groupedRow()
            }
            Section {
                NavigationLink("性格扩展") { ChatFishToneFlavorSettings() }
            }
            .groupedRow()
        }
        .groupedList()
        .task { if !draft.ready { await load() } }
    }

    private var settings: some View {
        Section("语气设置") {
            Toggle("启用语气规则", isOn: draft.flag("enabled", default: true))
            Toggle("使用原版聊天语气", isOn: Binding(get: { originalTone }, set: { enabled in
                Task { await setOriginalTone(enabled) }
            }))
            .disabled(savingOriginalTone)
            Picker("改写力度", selection: draft.string("strength", default: "light")) {
                Text("关闭").tag("off")
                Text("轻").tag("light")
                Text("中").tag("normal")
                Text("强").tag("max")
            }
            Toggle("语病层", isOn: draft.flag("grammar", default: true))
            Picker("微标记力度", selection: draft.string("marks", default: "light")) {
                Text("关闭").tag("off")
                Text("轻").tag("light")
                Text("中").tag("normal")
                Text("强").tag("max")
            }
            LabeledContent("种子") {
                TextField("种子", value: draft.number("seed", default: 7), format: .number.grouping(.never))
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
            }
            Button("保存设置") {
                Task { await draft.save(using: app.client, to: "api/fish-tone/config") }
            }
            .disabled(draft.changes.isEmpty)
        }
        .groupedRow()
    }

    private var preview: some View {
        Section {
            TextField("输入要试写的一段话", text: $input, axis: .vertical)
                .lineLimit(3...8)
            Button("生成预览") { Task { await generatePreview() } }
                .disabled(draft.busy || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let result {
                Text(verbatim: result["text"].string ?? "").textSelection(.enabled)
                let stats = result["stats"]
                LabeledContent("语尾", value: String(stats["tails"].int ?? 0))
                LabeledContent("犹豫词", value: String(stats["hesitations"].int ?? 0))
                LabeledContent("补充词", value: String(stats["fillers"].int ?? 0))
                if let ratio = stats["uselessness"].double {
                    LabeledContent("新增字数占比", value: ratio.formatted(.percent.precision(.fractionLength(1))))
                }
            }
        } header: {
            Text("改写预览")
        } footer: {
            Text("预览使用当前的力度和种子。语病层保存后生效。")
        }
        .groupedRow()
    }

    private func load() async {
        await draft.perform {
            let client = app.client
            async let settings = client.chatPluginRequest("api/fish-tone/status")
            async let preferences = LearningClient(engine: client).call("chatPlugins.preferences.get", as: JSON.self)
            let (status, prefs) = try await (settings, preferences)
            draft.replace(with: status)
            originalTone = prefs["toneOriginal"].bool ?? false
        }
    }

    private func setOriginalTone(_ enabled: Bool) async {
        guard !savingOriginalTone else { return }
        savingOriginalTone = true
        defer { savingOriginalTone = false }
        do {
            let result = try await LearningClient(engine: app.client).call(
                "chatPlugins.preferences.set", ["key": "toneOriginal", "enabled": .bool(enabled)], as: JSON.self
            )
            originalTone = result["toneOriginal"].bool ?? false
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func generatePreview() async {
        await draft.perform {
            result = nil
            result = try await app.client.chatPluginRequest("api/fish-tone/preview", body: [
                "text": .string(input), "strength": draft.values["strength"] ?? "light",
                "seed": draft.values["seed"] ?? 7,
                "marks": draft.values["marks"] ?? "light", "grammar": draft.values["grammar"] ?? true,
            ])
        }
    }
}

private struct FishToneChats: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        List {
            if !app.botTeam.bots.isEmpty {
                Section("Bot") {
                    ForEach(app.botTeam.bots) { bot in
                        FishToneChatSwitch(kind: "bot", id: bot.id, title: bot.name)
                    }
                }
                .groupedRow()
            }
            if !app.botTeam.rooms.isEmpty {
                Section("群聊") {
                    ForEach(app.botTeam.rooms) { room in
                        FishToneChatSwitch(kind: "room", id: room.id, title: app.botTeam.name(of: room))
                    }
                }
                .groupedRow()
            }
            if app.botTeam.bots.isEmpty && app.botTeam.rooms.isEmpty {
                Text("还没有 Bot 或群聊")
            }
        }
        .groupedList()
        .navigationTitle("生效的聊天")
        .navigationBarTitleDisplayMode(.inline)
        .task { await app.botTeam.refreshState() }
    }
}

private struct FishToneChatSwitch: View {
    @Environment(AppModel.self) private var app
    @State private var enabled: Bool?
    @State private var busy = false
    let kind: String
    let id: String
    let title: String

    private struct StateResponse: Decodable { let enabled: Bool }
    private var target: [String: JSON] { ["kind": .string(kind), "id": .string(id)] }

    var body: some View {
        Toggle(isOn: Binding(get: { enabled ?? false }, set: { value in
            Task { await request(value) }
        })) {
            Text(verbatim: title)
        }
        .disabled(enabled == nil || busy)
        .task(id: app.generation) { await request() }
    }

    private func request(_ value: Bool? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            var params = target
            if let value { params["enabled"] = .bool(value) }
            let response = try await LearningClient(engine: app.client).call(
                value == nil ? "chatPlugins.tone.get" : "chatPlugins.tone.set", params, as: StateResponse.self
            )
            if !Task.isCancelled { enabled = response.enabled }
        } catch {
            if !Task.isCancelled { app.showToast(error.localizedDescription, tone: .warning) }
        }
    }
}
