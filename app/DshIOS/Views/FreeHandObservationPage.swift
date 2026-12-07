import SwiftUI

struct FreeHandObservationPage: View {
    @Environment(AppModel.self) private var app
    @State private var snapshot: Snapshot?
    @State private var busy = false
    @State private var failed = false

    private struct Snapshot: Decodable {
        struct Sample: Decodable {
            let attempts: Int
            let elapsedMs: Int
            let promptTokens: Int?
        }
        let available: Bool
        let enabled: Bool
        let latest: Sample?
    }

    var body: some View {
        Form {
            Section {
                if let snapshot, snapshot.available {
                    Toggle("模型用量观测", isOn: Binding(get: { snapshot.enabled }, set: { enabled in
                        Task { await update(enabled) }
                    }))
                    .disabled(busy)
                } else if snapshot != nil {
                    Text("当前引擎不支持模型用量观测")
                } else if !failed {
                    ProgressView()
                }
            } footer: {
                Text("只在本机记录普通会话的模型用量和耗时。关闭后清除本次运行的统计。")
            }
            if let latest = snapshot?.latest {
                Section("最近一轮观测") {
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

    private func update(_ enabled: Bool? = nil) async {
        guard !busy else { return }
        busy = true
        failed = false
        defer { busy = false }
        let client = app.client
        do {
            let result = try await client.chatPluginRequest("api/firefly/observation", body: enabled.map { .object(["enabled": .bool($0)]) })
            guard app.client.origin == client.origin, !Task.isCancelled else { return }
            snapshot = try result.decode(Snapshot.self)
        } catch {
            if !Task.isCancelled { failed = true; snapshot = nil }
        }
    }
}
