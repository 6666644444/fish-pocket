import SwiftUI

struct ChatMemeWikiSettings: View {
    @Environment(AppModel.self) private var app
    @State private var draft = ChatPluginSettingsDraft()
    @State private var versionNotice: String?
    @State private var syncStatus: JSON?
    @State private var trackingSync = false
    @State private var allowPrefetch = true
    @State private var savingPrefetch = false

    private let base = "api/memewiki"

    var body: some View {
        List {
            ChatPluginSettingStatus(draft: draft, retry: load)
            if draft.ready {
                settings.disabled(draft.busy)
                library
                Section {
                    NavigationLink("梗维基反馈") { ChatMemeFeedback() }
                }
                .groupedRow()
            }
        }
        .groupedList()
        .task { await load() }
        .task(id: trackingSync) { if trackingSync { await followSync() } }
    }

    private var settings: some View {
        Section {
            Toggle("在聊天中自动预查", isOn: Binding(get: { allowPrefetch }, set: { enabled in
                Task { await setPrefetch(enabled) }
            }))
            .disabled(savingPrefetch)
            Toggle("自定义玩梗尺度", isOn: draft.flag("串子开关"))
            if draft.values["串子开关"]?.bool == true {
                let level = draft.number("串子程度", default: 50)
                Stepper(value: level, in: 0...100) {
                    LabeledContent("玩梗尺度", value: String(level.wrappedValue))
                }
            }
            Button("保存设置") { Task { await draft.save(using: app.client, to: base + "/config") } }
                .disabled(draft.changes.isEmpty)
        } header: {
            Text("聊天设置")
        } footer: {
            Text("玩梗尺度只在自动预查命中时生效。")
        }
        .groupedRow()
    }

    private var library: some View {
        Section("词库") {
            NavigationLink {
                ChatMemeDictionary(writable: draft.values["writable"]?.bool == true)
            } label: {
                LabeledContent("查找和管理词条", value: String(draft.values["total"]?.int ?? 0))
            }
            Button("更新词库") { Task { await startSync() } }
                .disabled(trackingSync || draft.busy)
            if let syncStatus {
                switch syncStatus["状态"].string {
                case "running":
                    ProgressView("正在更新词库")
                    if let last = syncStatus["输出"].array.last?.string { Text(verbatim: last).font(.footnote) }
                case "done":
                    LabeledContent("新增词条", value: String(syncStatus["新增"].int ?? 0))
                case "error":
                    Text(verbatim: syncStatus["错误"].string ?? "").foregroundStyle(Palette.removed)
                default: EmptyView()
                }
            }
            Button("检查插件版本") { Task { await checkVersion() } }.disabled(draft.busy)
            if let versionNotice { Text(verbatim: versionNotice).font(.footnote) }
        }
        .groupedRow()
    }

    private func load() async {
        await draft.perform {
            let engine = app.client
            let learning = LearningClient(engine: engine)
            async let status = engine.chatPluginRequest(base + "/state")
            async let prefs = learning.call("chatPlugins.preferences.get", as: JSON.self)
            async let sync = engine.chatPluginRequest(base + "/sync")
            let (config, preferences, progress) = try await (status, prefs, sync)
            if draft.ready {
                for (key, value) in config.object { draft.updateUnedited(key, value: value) }
            } else {
                draft.replace(with: config)
            }
            allowPrefetch = (preferences["memePrefetch"].bool ?? true) && (config["自动思考梗"].bool ?? true)
            syncStatus = progress
            trackingSync = progress["状态"].string == "running"
        }
    }

    private func setPrefetch(_ enabled: Bool) async {
        guard !savingPrefetch else { return }
        savingPrefetch = true
        defer { savingPrefetch = false }
        do {
            if enabled {
                let config = try await app.client.chatPluginRequest(base + "/config", body: ["自动思考梗": true])
                draft.updateUnedited("自动思考梗", value: config["自动思考梗"])
            }
            let result = try await LearningClient(engine: app.client).call(
                "chatPlugins.preferences.set", ["key": "memePrefetch", "enabled": .bool(enabled)], as: JSON.self
            )
            allowPrefetch = result["memePrefetch"].bool ?? false
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func startSync() async {
        await draft.perform {
            _ = try await app.client.chatPluginRequest(base + "/sync", body: [:])
            trackingSync = true
        }
    }

    private func followSync() async {
        do {
            while !Task.isCancelled {
                let status = try await app.client.chatPluginRequest(base + "/sync")
                syncStatus = status
                guard status["状态"].string == "running" else {
                    let state = try await app.client.chatPluginRequest(base + "/state")
                    // A dictionary sync can finish while a settings draft is being edited.
                    draft.updateUnedited("total", value: state["total"])
                    trackingSync = false
                    return
                }
                try await Task.sleep(for: .seconds(2))
            }
        } catch {
            if !Task.isCancelled {
                trackingSync = false
                app.showToast(error.localizedDescription, tone: .warning)
            }
        }
    }

    private func checkVersion() async {
        await draft.perform {
            let state = try await app.client.chatPluginRequest(base + "/check-update")
            let current = state["当前"].string ?? ""
            let latest = state["最新"].string ?? ""
            versionNotice = state["有更新"].bool == true
                ? String(localized: "已安装 \(current)，可更新到 \(latest)")
                : String(localized: "当前版本 \(current)")
        }
    }
}

private struct ChatMemeDictionary: View {
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var items: [JSON] = []
    @State private var total = 0
    @State private var busy = false
    @State private var error: String?
    @State private var editing: MemeEntry?
    @State private var revision = 0
    let writable: Bool

    var body: some View {
        List {
            Section {
                if let error { Text(verbatim: error).foregroundStyle(Palette.removed) }
                ForEach(items, id: \.self) { item in
                    if let title = item["title"].string {
                        Button { editing = MemeEntry(title: title) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: title).foregroundStyle(Palette.ink)
                                if let summary = item["summary"].string, !summary.isEmpty {
                                    Text(verbatim: summary).font(.footnote).foregroundStyle(Palette.secondary).lineLimit(2)
                                }
                            }
                        }
                    }
                }
                if busy { ProgressView() }
                else if items.count < total {
                    Button("加载更多") { Task { await load(query, append: true) } }
                } else if items.isEmpty && error == nil {
                    Text("没有找到词条")
                }
            }
            .groupedRow()
        }
        .groupedList()
        .searchable(text: $query, prompt: "搜索标题、标签或别名")
        .navigationTitle("梗百科词库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if writable {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { editing = MemeEntry(title: "") } label: { Image(systemName: "plus") }
                        .accessibilityLabel("新建词条")
                }
            }
        }
        .task(id: "\(query)/\(revision)") {
            let term = query
            items = []
            total = 0
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await load(term, append: false)
        }
        .sheet(item: $editing) { entry in
            NavigationStack {
                ChatMemeEntrySettings(title: entry.title, writable: writable) { revision += 1 }
            }
        }
    }

    private func load(_ term: String, append: Bool) async {
        if append && busy { return }
        busy = true
        error = nil
        let offset = append ? items.count : 0
        defer { if query == term && !Task.isCancelled { busy = false } }
        do {
            let result = try await app.client.chatPluginRequest("api/memewiki/list", query: [
                .init(name: "q", value: term), .init(name: "offset", value: String(offset)), .init(name: "limit", value: "40"),
            ])
            guard query == term, !Task.isCancelled else { return }
            total = result["total"].int ?? 0
            if append { items.append(contentsOf: result["items"].array) }
            else { items = result["items"].array }
        } catch {
            if query == term, !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct MemeEntry: Identifiable {
    let title: String
    var id: String { title }
}

private struct ChatMemeEntrySettings: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ChatPluginSettingsDraft()
    @State private var confirmingDelete = false
    @State private var confirmingUpload = false
    @State private var uploaded = false
    let title: String
    let writable: Bool
    let changed: () -> Void

    var body: some View {
        List {
            ChatPluginSettingStatus(draft: draft, retry: load)
            if draft.ready {
                Section {
                    TextField("标题", text: draft.string("title"))
                    TextField("标签", text: draft.string("tags"))
                    TextField("别名", text: draft.string("aliases"))
                    field("释义", "summary")
                    field("用法", "usage")
                    field("来源", "origin")
                    field("其他", "other")
                }
                .groupedRow()
                .disabled(!writable || draft.busy)
                if writable {
                    Section {
                        Button("保存词条") { Task { await save() } }
                            .disabled(draft.changes.isEmpty || draft.string("title").wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if !title.isEmpty {
                            Button("上传到梗维基") { confirmingUpload = true }.disabled(!draft.changes.isEmpty)
                            if uploaded { Text("已提交审核") }
                            Button("删除词条", role: .destructive) { confirmingDelete = true }
                        }
                    }
                    .groupedRow()
                    .disabled(draft.busy)
                }
            }
        }
        .groupedList()
        .navigationTitle(title.isEmpty ? "新建词条" : "词条详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        .task { await load() }
        .alert("删除这个词条？", isPresented: $confirmingDelete) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { Task { await delete() } }
        }
        .alert("把正文提交到梗维基审核？", isPresented: $confirmingUpload) {
            Button("取消", role: .cancel) {}
            Button("提交") { Task { await upload() } }
        }
    }

    private func field(_ label: LocalizedStringKey, _ key: String) -> some View {
        TextField(label, text: draft.string(key), axis: .vertical).lineLimit(2...8)
    }

    private func load() async {
        await draft.perform {
            if title.isEmpty { draft.replace(with: [:]); return }
            let result = try await app.client.chatPluginRequest("api/memewiki/get", query: [.init(name: "title", value: title)])
            draft.replace(with: result["item"])
        }
    }

    private func save() async {
        await draft.perform {
            let name = draft.string("title").wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
            var item = draft.values
            item.removeValue(forKey: "slug")
            item["title"] = .string(name)
            if !title.isEmpty {
                item["oldTitle"] = .string(title)
            } else {
                do {
                    _ = try await app.client.chatPluginRequest("api/memewiki/get", query: [.init(name: "title", value: name)])
                    throw EngineError(code: nil, message: String(localized: "已经有同名词条"), detail: .null)
                } catch let error as EngineError where error.code == "HTTP_404" {
                    // The title is available.
                }
            }
            _ = try await app.client.chatPluginRequest("api/memewiki/save", body: .object(item))
            changed()
            dismiss()
        }
    }

    private func delete() async {
        await draft.perform {
            _ = try await app.client.chatPluginRequest("api/memewiki/delete", body: ["title": .string(title)])
            changed()
            dismiss()
        }
    }

    private func upload() async {
        await draft.perform {
            _ = try await app.client.chatPluginRequest("api/memewiki/upload", body: ["title": .string(title)])
            uploaded = true
        }
    }
}

private struct ChatMemeFeedback: View {
    @Environment(AppModel.self) private var app
    @State private var draft = ChatPluginSettingsDraft()
    @State private var confirmingConnection = false

    var body: some View {
        List {
            ChatPluginSettingStatus(draft: draft, retry: load)
            if draft.ready {
                Section {
                    TextField("提交昵称", text: draft.string("昵称"))
                    TextField("联系方式", text: draft.string("联系方式"))
                        .textInputAutocapitalization(.never)
                    Button("保存资料") { Task { await save() } }.disabled(draft.changes.isEmpty)
                    Button("连接梗维基") { confirmingConnection = true }
                        .disabled(draft.string("联系方式").wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if draft.values["已领证"]?.bool == true {
                        LabeledContent("凭证有效期", value: draft.values["有效期"]?.string ?? "")
                    }
                }
                .groupedRow()
                .disabled(draft.busy)
                Section("提交记录") {
                    if draft.values["已领证"]?.bool == true {
                        NavigationLink("提交纠正") { ChatMemeCorrection() }
                    }
                    Button("刷新审核状态") { Task { await refresh() } }.disabled(draft.busy || !draft.changes.isEmpty)
                    ForEach(draft.values["提交记录"]?.array ?? [], id: \.self) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: item["标题"].string ?? "")
                            Text(verbatim: item["时间"].string ?? "").font(.footnote)
                            Text(verbatim: item["状态"].string ?? "").font(.footnote)
                            if let note = item["审核"].string, !note.isEmpty { Text(verbatim: note).font(.footnote) }
                        }
                    }
                }
                .groupedRow()
            }
        }
        .groupedList()
        .navigationTitle("梗维基反馈")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .alert("把昵称和联系方式发送给梗维基？", isPresented: $confirmingConnection) {
            Button("取消", role: .cancel) {}
            Button("连接") { Task { await connect() } }
        } message: {
            Text("梗维基会用这些资料发放提交词条所需的凭证。")
        }
    }

    private func read() async throws {
        let reply = try await app.client.chatPluginRequest("api/memewiki/feedback")
        draft.replace(with: reply)
    }

    private func load() async { await draft.perform { try await read() } }

    private func write() async throws {
        guard !draft.changes.isEmpty else { return }
        _ = try await app.client.chatPluginRequest("api/memewiki/config", body: [
            "提交昵称": draft.values["昵称"] ?? "",
            "联系方式": draft.values["联系方式"] ?? "",
        ])
    }

    private func save() async {
        await draft.perform {
            try await write()
            try await read()
        }
    }

    private func connect() async {
        await draft.perform {
            try await write()
            _ = try await app.client.chatPluginRequest("api/memewiki/feedback/claim", body: [:])
            try await read()
        }
    }

    private func refresh() async {
        await draft.perform {
            _ = try await app.client.chatPluginRequest("api/memewiki/feedback/refresh", body: [:])
            try await read()
        }
    }
}

private struct ChatMemeCorrection: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var addition = ""
    @State private var reason = ""
    @State private var section = "用法"
    @State private var confirmation = false
    @State private var busy = false
    @State private var error: String?

    private var valid: Bool {
        [title, addition, reason].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        List {
            Section {
                TextField("词条标题", text: $title)
                TextField("补充到哪个小节", text: $section)
                TextField("要补充的内容", text: $addition, axis: .vertical).lineLimit(3...8)
                TextField("修改原因", text: $reason, axis: .vertical).lineLimit(2...6)
                Button("提交审核") { confirmation = true }.disabled(!valid)
            }
            .groupedRow()
            .disabled(busy)
            if busy { ProgressView() }
            if let error { Text(verbatim: error).foregroundStyle(Palette.removed) }
        }
        .groupedList()
        .navigationTitle("提交纠正")
        .navigationBarTitleDisplayMode(.inline)
        .alert("把这段纠正发送到梗维基？", isPresented: $confirmation) {
            Button("取消", role: .cancel) {}
            Button("提交") { Task { await submit() } }
        }
    }

    private func submit() async {
        guard !busy, valid else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            _ = try await app.client.chatPluginRequest("api/memewiki/feedback/submit", body: [
                "title": .string(title), "addition": .string(addition),
                "section": .string(section), "reason": .string(reason),
            ])
            app.showToast(String(localized: "已提交审核"))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
