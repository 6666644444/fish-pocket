import SwiftUI

struct FreeHandObservationPage: View {
    @Environment(AppModel.self) private var app
    @State private var snapshot: Snapshot?
    @State private var busy = false
    @State private var failed = false

    private struct Snapshot: Decodable {
        struct Sample: Decodable {
            let kind: String?
            let attempts: Int
            let elapsedMs: Int
            let promptTokens: Int?
        }
        let available: Bool
        let enabled: Bool
        let includeBots: Bool?
        let latest: Sample?
    }

    var body: some View {
        Form {
            Section {
                if let snapshot, snapshot.available {
                    Toggle("模型用量观测", isOn: Binding(get: { snapshot.enabled }, set: { enabled in
                        Task { await update(["enabled": .bool(enabled)]) }
                    }))
                    .disabled(busy)
                    if snapshot.enabled, let includeBots = snapshot.includeBots {
                        Toggle("计入 Bot 私聊", isOn: Binding(get: { includeBots }, set: { enabled in
                            Task { await update(["includeBots": .bool(enabled)]) }
                        }))
                        .disabled(busy)
                    }
                } else if snapshot != nil {
                    Text("当前引擎不支持模型用量观测")
                } else if !failed {
                    ProgressView()
                }
            } footer: {
                Text("在本机记录你发起的对话轮次的模型用量和耗时。更改开关会清除最近一轮的统计。")
            }
            if let latest = snapshot?.latest {
                Section("最近一轮观测") {
                    if latest.kind == "bot" { Text("Bot 私聊").foregroundStyle(.secondary) }
                    LabeledContent("模型请求次数", value: latest.attempts.formatted())
                    LabeledContent("模型耗时", value: Duration.milliseconds(latest.elapsedMs).formatted(.units(allowed: [.seconds, .milliseconds], maximumUnitCount: 2)))
                    LabeledContent("最后一次请求的输入 Token", value: latest.promptTokens?.formatted() ?? String(localized: "未知"))
                }
            }
            if failed {
                Text("刷新失败，请重试").foregroundStyle(.secondary)
            }
            Button("刷新") { Task { await update() } }.disabled(busy)
        }
        .navigationTitle("模型用量观测")
        .navigationBarTitleDisplayMode(.inline)
        .task { await update() }
        .refreshable { await update() }
    }

    private func update(_ patch: [String: JSON]? = nil) async {
        guard !busy else { return }
        busy = true
        failed = false
        defer { busy = false }
        let client = app.client
        do {
            let result = try await client.chatPluginRequest("api/firefly/observation", body: patch.map { .object($0) })
            guard app.client.origin == client.origin, !Task.isCancelled else { return }
            snapshot = try result.decode(Snapshot.self)
        } catch {
            if !Task.isCancelled { failed = true; snapshot = nil }
        }
    }
}
