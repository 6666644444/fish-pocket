import SwiftUI
import UIKit
import CryptoKit

/// This timeline starts when a visible local Bot chat receives turn/start.
/// It has a different origin from the engine's pre-step timeline. A mount is
/// not a pixel presentation, and navigation finishing is not JS completion.
struct FishDisplayTimes: Encodable, Equatable {
    var nativeTextMs: Int?
    var nativeMountMs: Int?
    var webLoadMs: Int?
}

enum FishCardStage { case text, mounted, webLoaded }
typealias FishCardWitness = @MainActor @Sendable (FishCardStage) -> Void

private enum FishCardWitnessKey: EnvironmentKey {
    static let defaultValue: FishCardWitness? = nil
}

extension EnvironmentValues {
    var fishCardWitness: FishCardWitness? {
        get { self[FishCardWitnessKey.self] }
        set { self[FishCardWitnessKey.self] = newValue }
    }
}

@MainActor
final class FishCardClock {
    private let now: () -> TimeInterval
    private var window: String?
    private var match: String?
    private var witness: FishCardWitness?
    private var values = FishDisplayTimes()
    private var cycle = UUID()
    var enabled: Bool { window != nil }

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    func configure(window: String?) {
        guard window != self.window else { return }
        self.window = window
        match = nil
        witness = nil
        cycle = UUID()
        values = FishDisplayTimes()
    }

    // A late callback after the user left the conversation must not make a
    // later visit look like a slow mount. Preserve completed counters only.
    func stopWatching() {
        guard witness != nil else { return }
        witness = nil
        cycle = UUID()
        if values.nativeMountMs == nil {
            match = nil
            values = FishDisplayTimes()
        }
    }

    private func key(_ session: String, _ turn: Int) -> String? {
        guard let window, turn >= 0 else { return nil }
        let input = [window, session, String(turn)].joined(separator: "\0")
        return Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
    }

    func start(session: String, turn: Int) -> FishCardWitness? {
        guard let key = key(session, turn) else { return nil }
        let started = now()
        let token = UUID()
        cycle = token
        match = key
        values = FishDisplayTimes()
        witness = { [weak self] stage in
            guard let self, self.cycle == token else { return }
            let elapsed = self.now() - started
            guard elapsed.isFinite, elapsed >= 0, elapsed <= 3600 else { return }
            let ms = Int((elapsed * 1000).rounded())
            switch stage {
            case .text: if self.values.nativeTextMs == nil { self.values.nativeTextMs = ms }
            case .mounted: if self.values.nativeMountMs == nil { self.values.nativeMountMs = ms }
            case .webLoaded: if self.values.webLoadMs == nil { self.values.webLoadMs = ms }
            }
        }
        return witness
    }

    func witness(session: String, turn: Int) -> FishCardWitness? {
        guard let match, match == key(session, turn) else { return nil }
        return witness
    }

    func sample(matching value: String?) -> FishDisplayTimes? {
        guard let match, match == value, values.nativeMountMs != nil else { return nil }
        return values
    }
}

extension FishTurnTiming {
    var summary: String {
        switch dominant {
        case .model: String(localized: "大部分时间在等待模型请求完成，包含网络和生成时间。")
        case .tools: String(localized: "大部分时间在工具步骤，可能包含等待输入的时间。")
        case .unknown: String(localized: "仅凭这次计时无法判断主要耗时环节。")
        }
    }

    var report: String? { report(display: nil) }

    func report(display: FishDisplayTimes?) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        var result = "Fish timing v2\n" + summary + "\nEngine (first events from pre-step, per turn)\n" + String(decoding: data, as: UTF8.self)
        if let display, let ui = try? encoder.encode(display) {
            result += "\niOS (first events from turn/start, may span multiple cards)\n" + String(decoding: ui, as: UTF8.self)
        }
        return result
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
        let displayWindow: String?
        let displayMatch: String?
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
                    if snapshot?.enabled == true, snapshot?.includeBots == true {
                        Text("重启或重连后，先打开此页再测试。设有排除的会话或线路时，不记录卡片界面耗时。")
                    }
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
                    if let timing = latest.timing {
                        let previousMatch = snapshot?.displayMatch
                        LabeledContent("整轮引擎耗时", value: Duration.milliseconds(timing.turnMs).formatted(.units(allowed: [.seconds, .milliseconds], maximumUnitCount: 2)))
                        LabeledContent("工具步骤耗时", value: Duration.milliseconds(timing.toolMs).formatted(.units(allowed: [.seconds, .milliseconds], maximumUnitCount: 2)))
                        LabeledContent("请求使用工具的次数", value: timing.toolsRequested.formatted())
                        LabeledContent("同一步重复请求次数", value: timing.repeated.formatted())
                        Text(verbatim: timing.summary)
                        CardPhaseRows(phases: timing.phases, display: app.cardClock.sample(matching: previousMatch))
                        if let count = timing.viewOverLimit, count > 0 {
                            LabeledContent("卡片超出大小限制的次数", value: count.formatted())
                        }
                        Text("报告仅含本轮计时与计数。私聊卡片可附界面加载时间，不含聊天内容、模型名称或账单。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("复制诊断报告") {
                            Task {
                                guard !busy else { return }
                                await update()
                                guard !Task.isCancelled, let current = self.snapshot, current.enabled,
                                      current.latest?.timing == timing, current.displayMatch == previousMatch,
                                      let report = timing.report(display: app.cardClock.sample(matching: current.displayMatch)) else { return }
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
            let state = try result.decode(Snapshot.self)
            if sessionId == nil || patch != nil {
                app.cardClock.configure(window: state.enabled && state.includeBots == true ? state.displayWindow : nil)
            }
            loaded = (generation, state)
        } catch {
            if app.generation == generation, !Task.isCancelled {
                app.cardClock.configure(window: nil)
                failed = true
                loaded = nil
            }
        }
    }
}

/// The display offsets are from a separate, matched window in a visible chat.
/// A page finishing navigation is not a measure of JavaScript execution.
private struct CardPhaseRows: View {
    let phases: CardLoadPhases
    let display: FishDisplayTimes?

    var body: some View {
        row("请求至首个输出", phases.outputWait)
        if let limit = phases.limitAt {
            Text("引擎返回了旧版的大小限制提示。下面列出首次被拒前后的用时。")
                .font(.footnote).foregroundStyle(.secondary)
            row("本轮开始至首次超限", limit)
            row("超限卡片的推理输出跨度", phases.limitReasoning)
            row("超限卡片的参数输出", phases.limitStreaming)
            row("首次超限至本轮结束", phases.afterLimit)
            if let count = phases.laterCalls {
                LabeledContent("超限后续步骤的工具调用次数", value: count.formatted())
            }
        }
        row("成功卡片请求前的耗时", phases.beforeCardRequest)
        row("成功卡片的推理输出跨度", phases.reasoning)
        row("卡片参数流式输出", phases.streaming)
        row("参数结束至工具调用", phases.dispatchWait)
        row("卡片调用至工具回执", phases.receiptWait)
        row("回执至本轮结束", phases.remaining)
        row("首段正文至内联卡片记录", phases.inlineRecorded)
        if phases.reasoning != nil || phases.limitReasoning != nil {
            Text("推理跨度从卡片参数之前的首段推理输出算到末段，含网络间隔。各项时间可能重叠。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if let display {
            row("界面计时起点至首次挂载", display.nativeMountMs)
            row("界面计时起点至网页加载完成", display.webLoadMs)
            Text("界面与引擎分别计时。多张卡片只记录各项第一次发生的时间，不能相加。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func row(_ title: LocalizedStringKey, _ ms: Int?) -> some View {
        if let ms, ms >= 0 {
            LabeledContent(title, value: Duration.milliseconds(ms).formatted(.units(allowed: [.seconds, .milliseconds], maximumUnitCount: 2)))
        }
    }
}
