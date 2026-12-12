import SwiftUI

struct FreeHandObservationPage: View {
    var sessionId: String? = nil
    @Environment(AppModel.self) private var app
    @State private var loaded: (generation: Int, snapshot: Snapshot)?
    @State private var busyGeneration: Int?
    @State private var failed = false
    private var snapshot: Snapshot? { loaded?.generation == app.generation ? loaded?.snapshot : nil }
    private var busy: Bool { busyGeneration == app.generation }

    private struct Snapshot: Decodable {
        struct Route: Decodable, Identifiable {
            let id: String
            let provider: String
            let model: String
        }
        struct Sample: Decodable {
            let kind: String?
            let attempts: Int
            let elapsedMs: Int
            let promptTokens: Int?
            let cacheReadTokens: Int?
            let cacheHitPercent: Int?
            let route: Route?
        }
        let available: Bool
        let enabled: Bool
        let includeBots: Bool?
        let latest: Sample?
        let excluded: Bool?
        let excludedRoutes: [Route]?
    }

    var body: some View {
        Form {
            Section {
                if let snapshot, snapshot.available {
                    if let excluded = snapshot.excluded {
                        Toggle("排除此会话", isOn: Binding(get: { excluded }, set: { excluded in
                            Task { await update(["excluded": .bool(excluded)]) }
                        }))
                        .disabled(busy)
                        if !snapshot.enabled { Text("全局观测已关闭").foregroundStyle(.secondary) }
                    } else if sessionId == nil {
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
                    }
                } else if snapshot != nil {
                    Text("当前引擎不支持模型用量观测")
                } else if !failed {
                    ProgressView()
                }
            } footer: {
                if sessionId != nil {
                    Text("排除后，不再记录此会话的用量。此设置不会影响其他会话。")
                } else {
                    Text("在本机记录你发起的对话轮次的模型用量和耗时。更改开关会清除最近一轮的统计。")
                }
            }
            if let latest = snapshot?.latest {
                Section("最近一轮观测") {
                    if latest.kind == "bot" { Text("Bot 私聊").foregroundStyle(.secondary) }
                    LabeledContent("模型请求次数", value: latest.attempts.formatted())
                    LabeledContent("模型耗时", value: Duration.milliseconds(latest.elapsedMs).formatted(.units(allowed: [.seconds, .milliseconds], maximumUnitCount: 2)))
                    LabeledContent("最后一次请求的输入 Token", value: latest.promptTokens?.formatted() ?? String(localized: "未知"))
                    LabeledContent("最后一次请求的缓存读取 Token", value: latest.cacheReadTokens?.formatted() ?? String(localized: "未知"))
                    if let percent = latest.cacheHitPercent {
                        LabeledContent("缓存读取占输入比例", value: "\(percent)%")
                    }
                    if let route = latest.route {
                        LabeledContent("模型", value: "\(route.model) · \(route.provider)")
                        Button("排除此模型线路") { Task { await update(["excludeRoute": .string(route.id)]) } }
                            .disabled(busy)
                    }
                }
            }
            if let routes = snapshot?.excludedRoutes, !routes.isEmpty {
                Section {
                    ForEach(routes) { route in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: "\(route.model) · \(route.provider)")
                            Button("恢复观测") { Task { await update(["includeRoute": .string(route.id)]) } }
                                .disabled(busy)
                        }
                    }
                } header: {
                    Text("已排除的模型线路")
                } footer: {
                    Text("按实际调用的模型和连接设置区分线路。开启全局观测后，恢复的线路才会被记录。")
                }
            }
            if failed {
                Text("刷新失败，请重试").foregroundStyle(.secondary)
            }
            Button("刷新") { Task { await update() } }.disabled(busy)
        }
        .navigationTitle("模型用量观测")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: app.generation) { await update() }
        .refreshable { await update() }
    }

    private func update(_ patch: [String: JSON]? = nil) async {
        let generation = app.generation
        guard busyGeneration != generation else { return }
        busyGeneration = generation
        failed = false
        defer { if busyGeneration == generation { busyGeneration = nil } }
        do {
            let query = sessionId.map { [URLQueryItem(name: "session", value: $0)] } ?? []
            let result = try await app.client.chatPluginRequest("api/firefly/observation", query: query, body: patch.map { .object($0) })
            guard app.generation == generation, !Task.isCancelled else { return }
            loaded = (generation, try result.decode(Snapshot.self))
        } catch {
            if app.generation == generation, !Task.isCancelled { failed = true; loaded = nil }
        }
    }
}
