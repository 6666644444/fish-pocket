import SwiftUI
import UIKit

/// A single opted-in engine turn. This type deliberately cannot encode a
/// conversation, tool argument, model name, route or error string.
struct FishTurnTiming: Codable, Equatable {
    let turnMs, modelMs, toolMs, attempts, repeated, failed, batches, toolsRequested: Int
    let inputTokens, outputTokens: Int?

    enum Dominant { case model, tools, unknown }
    var dominant: Dominant {
        // Only attribute a clear majority. Tool batches can include waiting
        // for user input and model time includes provider/network latency.
        guard turnMs > 0, modelMs >= 0, toolMs >= 0, modelMs <= turnMs, toolMs <= turnMs else { return .unknown }
        let threshold = Double(turnMs) * 2 / 3
        if Double(modelMs) >= threshold && Double(toolMs) < threshold { return .model }
        if Double(toolMs) >= threshold && Double(modelMs) < threshold { return .tools }
        return .unknown
    }

    var summary: String {
        switch dominant {
        case .model: String(localized: "大部分时间在等待模型请求完成，包含网络和生成时间。")
        case .tools: String(localized: "大部分时间在工具步骤，可能包含等待输入的时间。")
        case .unknown: String(localized: "仅凭这次计时无法判断主要耗时环节。")
        }
    }

    var report: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return "Fish timing v1\n" + summary + "\n" + String(decoding: data, as: UTF8.self)
    }
}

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
            let timing: FishTurnTiming?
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
                    if let timing = latest.timing, let report = timing.report {
                        LabeledContent("整轮引擎耗时", value: Duration.milliseconds(timing.turnMs).formatted(.units(allowed: [.seconds, .milliseconds], maximumUnitCount: 2)))
                        LabeledContent("工具步骤耗时", value: Duration.milliseconds(timing.toolMs).formatted(.units(allowed: [.seconds, .milliseconds], maximumUnitCount: 2)))
                        LabeledContent("请求使用工具的次数", value: timing.toolsRequested.formatted())
                        LabeledContent("同一步重复请求次数", value: timing.repeated.formatted())
                        Text(verbatim: timing.summary)
                        Text("仅含本轮引擎统计，不含聊天内容、模型名称、屏幕渲染或账单。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("复制诊断报告") {
                            Task {
                                guard !busy else { return }
                                await update()
                                guard !Task.isCancelled, snapshot?.enabled == true, snapshot?.latest?.timing == timing else { return }
                                UIPasteboard.general.setItems([["public.utf8-plain-text": report]],
                                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                                app.showToast(String(localized: "已复制"), tone: .success)
                            }
                        }
                        .disabled(busy)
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
