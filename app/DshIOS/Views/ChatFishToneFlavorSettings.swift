import SwiftUI

struct ChatFishToneFlavorSettings: View {
    @Environment(AppModel.self) private var app
    @State private var draft = ChatPluginSettingsDraft()
    @State private var input = "我把这条视频看了三遍。字幕一共二十二段。画面里只有她站在那儿说话。后面的部分我没看完。"
    @State private var output: String?
    @State private var query = ""
    @State private var matches: [JSON]?

    private let name = "dsh-fish-tone-flavor"
    private let spec = "github:MX3a48c5/dsh-fish-tone#b22b071644379ae8abb2640c412eef9ea2de49ee&path:/packages/dsh-fish-tone-flavor"
    private let base = "api/fish-flavor"
    private var package: PluginPackage? { app.plugins.package(name) }
    private var component: PluginRow? {
        package?.rows.first { $0.moduleName == name && $0.entryId != nil }
    }
    private var available: Bool {
        guard let package, package.installed, package.enabled, package.error == nil else { return false }
        return component?.enabled != false
    }

    var body: some View {
        List {
            if available {
                ChatPluginSettingStatus(draft: draft, retry: load)
                if draft.ready {
                    Group {
                        settings
                        preview
                        library
                    }
                    .disabled(draft.busy)
                }
            } else {
                installation
            }
        }
        .groupedList()
        .navigationTitle("性格扩展")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: available) { if available { await load() } }
    }

    private var installation: some View {
        Section {
            if let package, package.installed {
                if let error = package.error {
                    Text(verbatim: managementText(error)).foregroundStyle(Palette.removed)
                }
                if !package.enabled {
                    Button("启用插件") { Task { await app.plugins.setEnabled(package, true) } }
                        .disabled(package.switchLocked || app.plugins.isBusy(package))
                } else if let component, !component.enabled {
                    Button("启用插件") { Task { await app.plugins.setRowEnabled(component, true) } }
                        .disabled(component.locked || app.plugins.isBusy(component))
                }
            } else {
                Button("安装性格扩展") { app.pluginInstall.openDialog(spec: spec) }
            }
        }
        .groupedRow()
    }

    private var settings: some View {
        Section {
            Toggle("启用性格扩展", isOn: draft.flag("enabled"))
            Picker("性格", selection: draft.string("mode", default: "cute")) {
                Text("可爱").tag("cute")
                Text("抽象").tag("abstract")
            }
            Picker("密度", selection: draft.string("rate", default: "low")) {
                Text("低").tag("low")
                Text("中").tag("normal")
                Text("高").tag("high")
            }
            LabeledContent("种子") {
                TextField("种子", value: draft.number("seed", default: 7), format: .number.grouping(.never))
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
            }
            Button("保存设置") { Task { await draft.save(using: app.client, to: base + "/config") } }
                .disabled(draft.changes.isEmpty)
        } footer: {
            Text("性格扩展跟随人味语气选中的 Bot 和群聊，学习时暂停。")
        }
        .groupedRow()
    }

    private var preview: some View {
        Section("性格预览") {
            TextField("输入要试写的一段话", text: $input, axis: .vertical)
                .lineLimit(3...8)
            Button("生成预览") { Task { await generatePreview() } }
                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let output {
                Text(verbatim: output).textSelection(.enabled)
            }
        }
        .groupedRow()
    }

    private var library: some View {
        Section("热梗库") {
            TextField("搜索热梗", text: $query)
                .submitLabel(.search)
                .onSubmit { Task { await lookUp(query: query) } }
            Button("搜索") { Task { await lookUp(query: query) } }
            Button("抽一条") { Task { await lookUp(query: "", random: true) } }
            if let matches {
                if matches.isEmpty {
                    Text("没有找到词条")
                }
                ForEach(matches, id: \.self) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: item["term"].string ?? "").font(.headline)
                        ForEach(["template", "gloss", "usage", "source"], id: \.self) { field in
                            if let text = item[field].string, !text.isEmpty {
                                Text(verbatim: text).font(.footnote).foregroundStyle(Palette.secondary)
                            }
                        }
                    }
                    .textSelection(.enabled)
                }
            }
        }
        .groupedRow()
    }

    private func load() async {
        await draft.perform {
            let status = try await app.client.chatPluginRequest(base + "/status")
            draft.replace(with: status)
        }
    }

    private func generatePreview() async {
        await draft.perform {
            let result = try await app.client.chatPluginRequest(base + "/preview", body: [
                "text": .string(input), "mode": draft.values["mode"] ?? "cute",
                "rate": draft.values["rate"] ?? "low", "seed": draft.values["seed"] ?? 7,
            ])
            output = result["text"].string
        }
    }

    private func lookUp(query: String, random: Bool = false) async {
        await draft.perform {
            let result = try await app.client.chatPluginRequest(base + "/memes", query: [
                .init(name: "q", value: query), .init(name: "limit", value: "30"),
                .init(name: "random", value: random ? "1" : "0"),
            ])
            let entries = result["memes"].array
            if random { matches = entries.randomElement().map { [$0] } ?? [] }
            else { matches = entries }
        }
    }
}
