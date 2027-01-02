import SwiftUI

// Settings → 学习 → 深度研究 (milestone 5). Research is started by the model in a conversation
// (the engine's `deep_research` tool and the bundled deep-research skill); here the learner
// follows jobs, reads reports, resumes a paused job, cancels or deletes one, and chooses
// whether research may search the web. Engine: engine/plugins/learning research*.mjs.

struct ResearchOutlineItem: Codable, Hashable, Sendable {
    var title: String
    var overview: String
}

struct ResearchClarification: Codable, Hashable, Sendable {
    let questions: [String]
    var answers: String? = nil
    var refinedTopic: String? = nil
    var confirmedAt: Double? = nil
}

struct ResearchUsageSummary: Codable, Hashable, Sendable {
    let calls: Int
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let cacheWriteTokens: Int
    let estimatedCostCny: Double?
    let estimated: Bool
}

struct ResearchJob: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let sessionId: String?
    let topic: String
    /// "quick", "standard" or "deep".
    let depth: String
    /// "report", "notes", "comparison" or "learning_path".
    var mode: String? = nil
    let sources: [String]
    /// "planned", "running", "paused", "done", "failed" or "cancelled".
    let status: String
    let phase: String
    let progress: String
    let cancelRequested: Bool
    let callsUsed: Int
    let blocks: Int
    let blocksDone: Int
    let citations: Int
    let error: String?
    var outline: [ResearchOutlineItem]? = nil
    var awaitingOutline: Bool? = nil
    var clarification: ResearchClarification? = nil
    var awaitingClarification: Bool? = nil
    var usage: ResearchUsageSummary? = nil
    /// Only in `research.get`.
    let report: String?
    var partialReport: String?
    let createdAt: Double
    let updatedAt: Double

    var isActive: Bool { status == "running" || status == "planned" }
    var canResume: Bool { (status == "paused" || status == "planned" || status == "failed") && awaitingOutline != true && awaitingClarification != true }
}

struct ResearchClaim: Codable, Hashable, Sendable {
    let key: String
    let claim: String
    /// "corroborated", "single-source", "conflicting" or "refuted".
    let status: String
    let note: String
    let citations: [String]
}

struct ResearchStarted: Codable, Sendable {
    let started: Bool
    let reason: String?

    var displayReason: String? {
        reason == "原会话当前不可用" ? String(localized: "原会话当前不可用") : reason
    }
}

struct ResearchAppProvider: Codable, Hashable, Sendable {
    let provider: String
    let model: String
}

struct ResearchAPIProfile: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let api: String
    let baseURL: String
    let model: String
    let models: [String]
    let hasKey: Bool
    var requiresKeyConfirmation: Bool? = nil
}

struct ResearchConfig: Codable, Equatable, Sendable {
    var modelMode: String
    var appProvider: ResearchAppProvider?
    var activeProfileId: String?
    var profiles: [ResearchAPIProfile]
    var searchMode: String
    var searchKeys: [String: Bool]
    var clarifyBeforeRun: Bool? = nil
    var defaultMode: String? = nil
    var reportTokenLimit: Int? = nil
    var fallbackModels: [ResearchAppProvider]? = nil
    var requiresProfileSelection: Bool? = nil
    var suggestedProfileId: String? = nil

    var activeProfile: ResearchAPIProfile? {
        guard requiresProfileSelection != true else { return nil }
        guard let activeProfileId else { return profiles.first }
        return profiles.first { $0.id == activeProfileId } ?? profiles.first
    }
}

struct ResearchModelsReply: Codable, Sendable {
    let models: [String]
    let endpoint: String?
}

struct ResearchTestReply: Codable, Sendable {
    let ok: Bool
    let latencyMs: Int
    let reply: String
}

extension LearningClient {
    func researchJobs(offset: Int, limit: Int) async throws -> [ResearchJob] {
        try await call("research.list", ["offset": .number(Double(offset)), "limit": .number(Double(limit))])
    }
    func researchJob(_ id: Int) async throws -> ResearchJob { try await call("research.get", ["id": .number(Double(id))]) }
    func researchClaims(_ id: Int) async throws -> [ResearchClaim] { try await call("research.claims", ["id": .number(Double(id))]) }
    func resumeResearch(_ id: Int) async throws -> ResearchStarted { try await call("research.resume", ["id": .number(Double(id))]) }
    func confirmResearchClarification(_ id: Int, answers: String) async throws -> ResearchStarted {
        try await call("research.confirmClarification", [
            "id": .number(Double(id)),
            "answers": .string(answers),
        ])
    }
    func confirmResearchOutline(_ id: Int, subtopics: [ResearchOutlineItem]) async throws -> ResearchStarted {
        try await call("research.confirmOutline", [
            "id": .number(Double(id)),
            "subtopics": .array(subtopics.map { .object(["title": .string($0.title), "overview": .string($0.overview)]) }),
        ])
    }
    func saveResearchToNotebook(_ id: Int, notebookId: Int? = nil) async throws -> LearningNote {
        var params: [String: JSON] = ["id": .number(Double(id))]
        if let notebookId { params["notebookId"] = .number(Double(notebookId)) }
        return try await call("research.saveToNotebook", params)
    }
    func cancelResearch(_ id: Int) async throws -> ResearchJob { try await call("research.cancel", ["id": .number(Double(id))]) }
    func deleteResearch(_ id: Int) async throws {
        _ = try await call("research.delete", ["id": .number(Double(id))], as: LearningDeleted.self)
    }
    func setResearchWeb(_ on: Bool) async throws -> LearningSettings { try await call("settings.update", ["researchWeb": .bool(on)]) }
    func researchConfig() async throws -> ResearchConfig { try await call("research.config.get") }
    func updateResearchConfig(_ patch: [String: JSON]) async throws -> ResearchConfig { try await call("research.config.set", patch) }
    func fetchResearchModels(_ params: [String: JSON]) async throws -> ResearchModelsReply { try await call("research.models", params) }
    func testResearchAPI(_ params: [String: JSON]) async throws -> ResearchTestReply { try await call("research.test", params) }
}

enum ResearchText {
    static func status(_ job: ResearchJob) -> String {
        if job.awaitingClarification == true { return String(localized: "等待补充说明") }
        if job.awaitingOutline == true { return String(localized: "等待确认大纲") }
        return switch job.status {
        case "planned": String(localized: "等待开始")
        case "running": job.cancelRequested ? String(localized: "正在停止") : String(localized: "进行中")
        case "paused": String(localized: "已暂停")
        case "done": String(localized: "已完成")
        case "failed": String(localized: "失败")
        case "cancelled": String(localized: "已取消")
        default: job.status
        }
    }

    static func reportMode(_ mode: String?) -> String {
        switch mode ?? "report" {
        case "notes": String(localized: "精炼笔记")
        case "comparison": String(localized: "横向对比")
        case "learning_path": String(localized: "学习路径")
        default: String(localized: "深度报告")
        }
    }

    static func usageSummary(_ usage: ResearchUsageSummary) -> String {
        let cachePart = usage.cacheReadTokens > 0 ? "（缓存 \(usage.cacheReadTokens)）" : ""
        let tokens = "输入 \(usage.inputTokens)\(cachePart) / 输出 \(usage.outputTokens)"
        let cost = usage.estimatedCostCny.map { String(format: "约 ¥%.4f（估算）", $0) }
            ?? String(localized: "费用无法估算")
        return "\(tokens) · \(cost)"
    }

    static func pauseReason(_ job: ResearchJob) -> String? {
        guard job.status == "paused" else { return nil }
        let error = job.error?.lowercased() ?? ""
        if job.phase == "provider-no-account" || error.contains("no usable account for realm") {
            return String(localized: "当前模型线路没有可用账号。已保存进度，可稍后继续研究。")
        }
        if job.phase == "provider-rate-limited" || error.contains("gift_api_limited")
            || error.hasPrefix("429") || error.hasPrefix("http 429") {
            return String(localized: "模型服务限流。已保存进度，可稍后继续研究。")
        }
        if job.phase == "model-incomplete" || error.contains("the model returned no text") {
            return String(localized: "模型未生成完整正文。已保存进度，可继续研究。")
        }
        if job.phase == "provider-busy" {
            return String(localized: "模型服务暂时不可用，已保存研究进度。")
        }
        return nil
    }

    static func depth(_ depth: String) -> String {
        switch depth {
        case "quick": String(localized: "快速")
        case "deep": String(localized: "深入")
        default: String(localized: "标准")
        }
    }

    static func claim(_ status: String) -> String {
        switch status {
        case "corroborated": String(localized: "多个来源一致")
        case "single-source": String(localized: "只有一个来源")
        case "conflicting": String(localized: "来源之间有矛盾")
        case "refuted": String(localized: "被证据推翻")
        default: status
        }
    }

    static func apiProtocol(_ api: String) -> String {
        switch api {
        case "openai-completions": "OpenAI 兼容"
        case "openai-responses": "OpenAI Responses"
        case "anthropic-messages": "Anthropic Messages"
        case "google-generative-ai": "Google Gemini"
        default: api
        }
    }

    static func searchMode(_ mode: String) -> String {
        switch mode {
        case "auto": "自动（推荐）"
        case "app-web": "应用全局网页搜索"
        case "bocha": "博查 Bocha"
        case "tavily": "Tavily"
        case "brave": "Brave Search"
        case "exa": "Exa"
        default: mode
        }
    }

    static func modelSummary(_ config: ResearchConfig?) -> String {
        guard let config else { return "跟随当前聊天" }
        switch config.modelMode {
        case "custom":
            if config.requiresProfileSelection == true { return "自定义 API（需重新选择）" }
            if let profile = config.activeProfile {
                return profile.model.isEmpty ? profile.name : "\(profile.name) · \(profile.model)"
            }
            return "自定义 API（未配置）"
        case "app-provider":
            if let chosen = config.appProvider {
                return "\(chosen.provider) · \(chosen.model)"
            }
            return "已配置的提供商（未选）"
        default:
            return "跟随当前聊天"
        }
    }
}

struct ResearchListPage: View {
    @Environment(AppModel.self) private var app
    @State private var pages = LearningPages<ResearchJob>()
    @State private var settings: LearningSettings?
    @State private var config: ResearchConfig?
    @State private var showingCustomLimit = false
    @State private var customLimit = ""

    private var client: LearningClient { LearningClient(engine: app.client) }
    private var reportTokenLimit: Int { config?.reportTokenLimit ?? 32_768 }
    private var validCustomLimit: Int? {
        guard let value = Int(customLimit), (1_000...384_000).contains(value) else { return nil }
        return value
    }

    var body: some View {
        List {
            Section {
                NavigationLink {
                    ResearchAPIConfigPage(config: $config)
                } label: {
                    LabeledContent("研究模型与 API") {
                        Text(verbatim: ResearchText.modelSummary(config))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Toggle(isOn: Binding(get: { settings?.researchWeb ?? true }, set: { on in Task { await setWeb(on) } })) {
                    Text("研究时联网搜索")
                }
                .disabled(settings == nil)
                if settings?.researchWeb ?? true {
                    NavigationLink {
                        ResearchSearchConfigPage(config: $config)
                    } label: {
                        LabeledContent("研究搜索方式") {
                            Text(verbatim: ResearchText.searchMode(config?.searchMode ?? "auto"))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Picker("默认报告形态", selection: Binding(
                    get: { config?.defaultMode ?? "report" },
                    set: { value in Task { await updateResearchOption(["defaultMode": .string(value)]) } }
                )) {
                    Text("深度报告").tag("report")
                    Text("精炼笔记").tag("notes")
                    Text("横向对比").tag("comparison")
                    Text("学习路径").tag("learning_path")
                }
                .disabled(config == nil)
                LabeledContent("单次成稿 Token 上限") {
                    Menu {
                        ForEach([32_768, 70_000, 100_000], id: \.self) { limit in
                            Button { Task { await setReportTokenLimit(limit) } } label: {
                                Text(limit, format: .number)
                            }
                        }
                        Button("自定义") {
                            customLimit = String(reportTokenLimit)
                            showingCustomLimit = true
                        }
                    } label: {
                        Text(reportTokenLimit, format: .number)
                    }
                }
                .disabled(config == nil)
                Toggle("开跑前反问澄清", isOn: Binding(
                    get: { config?.clarifyBeforeRun ?? false },
                    set: { on in Task { await updateResearchOption(["clarifyBeforeRun": .bool(on)]) } }
                ))
                .disabled(config == nil)
            } header: {
                Text("模型与搜索")
            } footer: {
                Text("在任意会话里说「帮我深入研究……」即可开始。已支持网络 PDF 逐页解析与多搜索源自动兜底；开启「反问澄清」后遇到宽泛题目会先提问确认范围再检索。")
            }
            Section {
                if !pages.loaded {
                    ProgressView().frame(maxWidth: .infinity)
                } else if pages.rows.isEmpty && pages.error == nil {
                    Text("还没有研究任务。").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(pages.rows) { job in
                        NavigationLink { ResearchJobPage(jobId: job.id) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(job.topic).lineLimit(2)
                                Text("\(ResearchText.status(job)) · \(ResearchText.depth(job.depth)) · \(job.blocksDone)/\(job.blocks) 部分 · \(job.citations) 个来源")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                LearningPageFooter(pages: pages) { more in await load(more: more) }
            } header: {
                Text("研究任务")
            }
        }
        .alert("单次成稿 Token 上限", isPresented: $showingCustomLimit) {
            TextField("Token", text: $customLimit).keyboardType(.numberPad)
            Button("保存") {
                if let limit = validCustomLimit { Task { await setReportTokenLimit(limit) } }
            }
            .disabled(validCustomLimit == nil)
            Button("取消", role: .cancel) {}
        } message: {
            Text("请输入 1,000 到 384,000 之间的整数。")
        }
        .groupedList()
        .navigationTitle("深度研究")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load(more: Bool = false) async {
        await pages.load(more: more) { offset, limit in
            LearningBatch(try await client.researchJobs(offset: offset, limit: limit))
        }
        guard !more && !Task.isCancelled else { return }
        if let current = try? await client.settings() { settings = current }
        if let currentConfig = try? await client.researchConfig() { config = currentConfig }
    }

    private func setWeb(_ on: Bool) async {
        do { settings = try await client.setResearchWeb(on) } catch { app.showToast(error.localizedDescription, tone: .warning) }
    }

    private func updateResearchOption(_ patch: [String: JSON]) async {
        do { config = try await client.updateResearchConfig(patch) } catch { app.showToast(error.localizedDescription, tone: .warning) }
    }

    private func setReportTokenLimit(_ value: Int) async {
        await updateResearchOption(["reportTokenLimit": .number(Double(value))])
    }
}

struct ResearchJobPage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let jobId: Int
    @State private var job: ResearchJob?
    @State private var claims: [ResearchClaim] = []
    @State private var clarificationAnswers = ""
    @State private var confirmingClarification = false
    @State private var outlineDraft: [ResearchOutlineItem] = []
    @State private var confirmingOutline = false
    @State private var savingNote = false
    @State private var confirmingDelete = false

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        List {
            if let job {
                Section {
                    LabeledContent("状态") { Text(ResearchText.status(job)) }
                    if job.isActive && !job.progress.isEmpty {
                        LabeledContent("进度") {
                            if job.phase == "retrying" { Text("等待重试模型请求") }
                            else { Text(job.progress).lineLimit(2) }
                        }
                    }
                    LabeledContent("深度与形态") { Text("\(ResearchText.depth(job.depth)) · \(ResearchText.reportMode(job.mode))") }
                    LabeledContent("已研究") { Text("\(job.blocksDone)/\(job.blocks) 部分，\(job.citations) 个来源") }
                    if let usage = job.usage {
                        LabeledContent("用量与成本") {
                            Text(verbatim: ResearchText.usageSummary(usage))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    if let reason = ResearchText.pauseReason(job) {
                        Text(verbatim: reason).font(.footnote)
                    } else if let error = job.error { Text(error).font(.footnote).foregroundStyle(.red) }
                } header: {
                    Text(job.topic)
                }
                if job.awaitingClarification == true {
                    clarificationSection(job)
                }
                if job.awaitingOutline == true {
                    outlineConfirmSection
                }
                Section {
                    if job.canResume { Button("继续研究") { Task { await resume() } } }
                    if job.isActive && !job.cancelRequested { Button("停止研究", role: .destructive) { Task { await cancel() } } }
                    if !job.isActive { Button("删除", role: .destructive) { confirmingDelete = true } }
                } footer: {
                    if job.canResume { Text("会从中断的那一步接着做，已完成的部分不会重做。") }
                }
                if !claims.isEmpty {
                    Section {
                        ForEach(claims, id: \.key) { claim in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ResearchText.claim(claim.status)).font(.caption).foregroundStyle(claim.status == "corroborated" ? Color.secondary : Color.orange)
                                Text(claim.claim).font(.callout)
                            }
                        }
                    } header: {
                        Text("关键结论核查")
                    }
                }
                if let report = job.status == "done" ? job.report : job.partialReport {
                    Section {
                        Text(Self.markdown(report)).textSelection(.enabled)
                        if job.status == "done" {
                            Button {
                                Task { await saveToNotebook() }
                            } label: {
                                Label(savingNote ? "正在保存到笔记本…" : "保存到笔记本", systemImage: "book.closed")
                            }
                            .disabled(savingNote)
                        }
                        ShareButton({ [report] }) { Label("分享报告", systemImage: "square.and.arrow.up") }
                    } header: {
                        if job.status == "done" { Text("报告") }
                        else { Text("阶段性报告") }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .groupedList()
        .navigationTitle("研究 #\(jobId)")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("删除这个研究任务？", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("删除任务、来源和报告", role: .destructive) { Task { await delete() } }
        }
        .task { await load() }
        .task(id: job?.isActive == true) {
            while job?.isActive == true && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await load()
            }
        }
        .refreshable { await load() }
    }

    private func clarificationSection(_ job: ResearchJob) -> some View {
        let questions = job.clarification?.questions ?? []
        return Section {
            ForEach(Array(questions.enumerated()), id: \.offset) { idx, q in
                Text(verbatim: "\(idx + 1). \(q)")
                    .font(.subheadline)
            }
            TextField("补充你的具体要求（如省份、年份、重点维度…）", text: $clarificationAnswers, axis: .vertical)
                .lineLimit(2...5)
            Button {
                Task { await confirmClarification() }
            } label: {
                HStack {
                    Label("提交补充并开始研究", systemImage: "checkmark.circle.fill")
                    Spacer()
                    if confirmingClarification { ProgressView() }
                }
            }
            .disabled(confirmingClarification)
        } header: {
            Text("Phase 0 · 范围澄清")
        } footer: {
            Text("确认研究范围后再拆分检索，也可直接点击跳过补充按原题开跑。")
        }
    }

    private func confirmClarification() async {
        confirmingClarification = true
        defer { confirmingClarification = false }
        do {
            let started = try await client.confirmResearchClarification(jobId, answers: clarificationAnswers.trimmingCharacters(in: .whitespacesAndNewlines))
            if !started.started, let reason = started.displayReason { app.showToast(reason, tone: .warning) }
            Haptics.select()
            await load()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private var outlineConfirmSection: some View {
        Section {
            ForEach(outlineDraft.indices, id: \.self) { idx in
                VStack(alignment: .leading, spacing: 6) {
                    TextField("子主题 \(idx + 1)", text: $outlineDraft[idx].title)
                        .font(.subheadline.weight(.medium))
                    TextField("研究重点与问题（可选）", text: $outlineDraft[idx].overview, axis: .vertical)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1...3)
                }
                .padding(.vertical, 2)
            }
            .onDelete { offsets in outlineDraft.remove(atOffsets: offsets) }

            Button {
                outlineDraft.append(ResearchOutlineItem(title: "新子主题", overview: ""))
            } label: {
                Label("增加一个子主题", systemImage: "plus")
            }

            Button {
                Task { await confirmOutline() }
            } label: {
                HStack {
                    Label("确认大纲并开始研究", systemImage: "checkmark.circle.fill")
                    Spacer()
                    if confirmingOutline { ProgressView() }
                }
            }
            .disabled(confirmingOutline || outlineDraft.allSatisfy { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        } header: {
            Text("Phase 2 · 研究大纲确认")
        } footer: {
            Text("可直接修改、左滑删除或新增子主题，确认后引擎将并发检索网页、学术论文（arXiv）与知识库并生成报告。")
        }
    }

    /// The report's Markdown: inline styles and links rendered, line breaks kept.
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    private func load() async {
        do {
            let loadedJob = try await client.researchJob(jobId)
            job = loadedJob
            if loadedJob.awaitingOutline == true && outlineDraft.isEmpty {
                outlineDraft = loadedJob.outline ?? []
            }
            claims = (try? await client.researchClaims(jobId)) ?? []
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func confirmOutline() async {
        let cleaned = outlineDraft.compactMap { item -> ResearchOutlineItem? in
            let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            return ResearchOutlineItem(title: t, overview: item.overview.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard !cleaned.isEmpty else { return }
        confirmingOutline = true
        defer { confirmingOutline = false }
        do {
            let started = try await client.confirmResearchOutline(jobId, subtopics: cleaned)
            if !started.started, let reason = started.displayReason { app.showToast(reason, tone: .warning) }
            Haptics.select()
            await load()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func saveToNotebook() async {
        savingNote = true
        defer { savingNote = false }
        do {
            let note = try await client.saveResearchToNotebook(jobId)
            Haptics.select()
            app.showToast(String(localized: "已保存到「深度研究报告」笔记本：\(note.title)"), tone: .success)
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func resume() async {
        do {
            let started = try await client.resumeResearch(jobId)
            if !started.started, let reason = started.displayReason { app.showToast(reason, tone: .warning) }
            await load()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func cancel() async {
        do { job = try await client.cancelResearch(jobId) } catch { app.showToast(error.localizedDescription, tone: .warning) }
    }

    private func delete() async {
        do {
            try await client.deleteResearch(jobId)
            dismiss()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

// MARK: - Deep Research API & Search Configuration

private struct ResearchCatalogModel: Identifiable {
    let id: String
    let name: String
}

private struct ResearchCatalogGroup: Identifiable {
    let id: String
    let name: String
    let models: [ResearchCatalogModel]
}

struct ResearchAPIConfigPage: View {
    @Environment(AppModel.self) private var app
    @Binding var config: ResearchConfig?
    @State private var busy = false
    @State private var catalog: [ResearchCatalogGroup] = []
    @State private var loadingCatalog = false
    @State private var editingProfile: ResearchAPIProfile?
    @State private var showingNewProfile = false

    private var client: LearningClient { LearningClient(engine: app.client) }
    private var modelMode: String { config?.modelMode ?? "session" }

    var body: some View {
        List {
            Section {
                Picker("模型来源", selection: Binding(
                    get: { modelMode },
                    set: { next in Task { await save(["modelMode": .string(next)]) } }
                )) {
                    Text("跟随当前聊天").tag("session")
                    Text("软件已配置的提供商").tag("app-provider")
                    Text("自定义独立 API").tag("custom")
                }
                .disabled(busy || config == nil)
            } footer: {
                Text("切换后对新开始的深度研究及「继续研究」立即生效，无需重启会话。")
            }
            .groupedRow()

            if modelMode == "app-provider" {
                appProviderSection
            } else if modelMode == "custom" {
                customProfilesSection
            }
            if let config { fallbackSection(config) }
        }
        .groupedList()
        .navigationTitle("研究模型与 API")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .task(id: modelMode) {
            if modelMode == "app-provider" && catalog.isEmpty { await loadCatalog() }
        }
        .sheet(isPresented: $showingNewProfile) {
            ResearchAPIProfileSheet(existing: nil) { updated in
                config = updated
            }
        }
        .sheet(item: $editingProfile) { profile in
            ResearchAPIProfileSheet(existing: profile) { updated in
                config = updated
            }
        }
    }

    private func fallbackSection(_ config: ResearchConfig) -> some View {
        let models = config.fallbackModels ?? []
        return Section {
            ForEach(Array(models.enumerated()), id: \.offset) { position, route in
                HStack {
                    Text(verbatim: fallbackName(route, config: config))
                    Spacer()
                    if position > 0 {
                        Button {
                            var next = models
                            next.swapAt(position, position - 1)
                            Task { await saveFallbacks(next) }
                        } label: {
                            Image(systemName: "arrow.up").accessibilityLabel("上移")
                        }
                        .buttonStyle(.borderless)
                    }
                    Button(role: .destructive) {
                        Task { await saveFallbacks(models.filter { $0 != route }) }
                    } label: {
                        Image(systemName: "minus.circle").accessibilityLabel("移除")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Menu {
                ForEach(config.profiles.filter { !$0.model.isEmpty }) { profile in
                    fallbackOption(ResearchAppProvider(provider: "custom:\(profile.id)", model: ""), label: profile.name, current: models)
                }
                ForEach(catalog) { group in
                    Menu(group.name) {
                        ForEach(group.models) { model in
                            fallbackOption(ResearchAppProvider(provider: group.id, model: model.id), label: model.name, current: models)
                        }
                    }
                }
                if catalog.isEmpty {
                    Button("读取软件已配置的模型") { Task { await loadCatalog() } }
                }
            } label: {
                Label("添加备用模型", systemImage: "plus")
            }
            .disabled(models.count >= 8)
        } header: {
            Text("备用模型")
        } footer: {
            Text("遇到限流、服务过载或账号不可用时，按列表顺序尝试备用模型，已完成的研究步骤会保留。")
        }
        .disabled(busy)
        .groupedRow()
    }

    private func fallbackOption(_ route: ResearchAppProvider, label: String, current: [ResearchAppProvider]) -> some View {
        Button {
            Task { await saveFallbacks(current + [route]) }
        } label: {
            Text(verbatim: label)
        }
        .disabled(current.contains(route))
    }

    private func fallbackName(_ route: ResearchAppProvider, config: ResearchConfig) -> String {
        if let profile = config.profiles.first(where: { route.provider == "custom:\($0.id)" }) {
            return "\(profile.name) · \(profile.model)"
        }
        return "\(route.provider) · \(route.model)"
    }

    private func saveFallbacks(_ models: [ResearchAppProvider]) async {
        await save(["fallbackModels": .array(models.map {
            .object(["provider": .string($0.provider), "model": .string($0.model)])
        })])
    }

    @ViewBuilder
    private var appProviderSection: some View {
        if loadingCatalog {
            Section("可用模型") {
                ProgressView().frame(maxWidth: .infinity)
            }
            .groupedRow()
        } else if catalog.isEmpty {
            Section("可用模型") {
                Text("未读取到已配置的模型提供商，请先在「设置 → 模型」添加，或切换到「自定义独立 API」。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("重新读取") { Task { await loadCatalog() } }
            }
            .groupedRow()
        } else {
            ForEach(catalog) { group in
                Section {
                    ForEach(group.models) { item in
                        let selected = config?.appProvider?.provider == group.id && config?.appProvider?.model == item.id
                        Button {
                            Task {
                                await save([
                                    "modelMode": .string("app-provider"),
                                    "appProvider": .object(["provider": .string(group.id), "model": .string(item.id)]),
                                ])
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: item.name).foregroundStyle(Palette.ink)
                                    if item.name != item.id {
                                        Text(verbatim: item.id).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .disabled(busy)
                    }
                } header: {
                    Text(verbatim: group.name)
                }
                .groupedRow()
            }
        }
    }

    private var customProfilesSection: some View {
        Section {
            if config?.requiresProfileSelection == true {
                Text("当前自定义 API 不可用。请选择或添加配置后再继续。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let profiles = config?.profiles, !profiles.isEmpty {
                ForEach(profiles) { profile in
                    let active = config?.activeProfileId == profile.id
                    HStack(spacing: 12) {
                        Button {
                            Task {
                                await save([
                                    "modelMode": .string("custom"),
                                    "activeProfileId": .string(profile.id),
                                ])
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(verbatim: profile.name).foregroundStyle(Palette.ink)
                                        if profile.requiresKeyConfirmation == true {
                                            Text("密钥待验证").font(.caption2).foregroundStyle(.secondary)
                                        } else if profile.hasKey {
                                            Text("已设密钥").font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(verbatim: "\(ResearchText.apiProtocol(profile.api)) · \(profile.model.isEmpty ? "未选模型" : profile.model)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text(verbatim: profile.baseURL)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if active {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                } else if config?.suggestedProfileId == profile.id {
                                    Text("建议选择").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)

                        Button {
                            editingProfile = profile
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .foregroundStyle(.secondary)
                                .padding(6)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("编辑配置")
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) {
                            Task { await save(["deleteProfileId": .string(profile.id)]) }
                        }
                        Button("编辑") {
                            editingProfile = profile
                        }
                    }
                }
            } else {
                Text("还没有自定义 API 配置。点击下方添加后，可直接读取该 API 提供的模型列表并随时切换。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                showingNewProfile = true
            } label: {
                Label("添加自定义 API", systemImage: "plus")
            }
            .disabled(busy)
        } header: {
            Text("已保存的 API 配置")
        } footer: {
            Text("点一下配置即可设为当前使用，点右侧按钮或左滑可编辑、重新读取模型列表或删除。API Key 仅保存在本机凭据库中，不会随学习导出泄露。")
        }
        .groupedRow()
    }

    private func reload() async {
        if let loaded = try? await client.researchConfig() { config = loaded }
        if modelMode == "app-provider" { await loadCatalog() }
    }

    private func loadCatalog() async {
        guard !loadingCatalog else { return }
        loadingCatalog = true
        defer { loadingCatalog = false }
        guard let value = try? await app.client.call("session/modelCatalog") else { return }
        catalog = value["groups"].array.compactMap { group in
            let id = group["id"].string ?? ""
            guard !id.isEmpty else { return nil }
            let name = group["name"].string ?? id
            let models: [ResearchCatalogModel] = group["models"].array.compactMap { m in
                guard let mid = m["id"].string, !mid.isEmpty else { return nil }
                return ResearchCatalogModel(id: mid, name: m["name"].string ?? mid)
            }
            guard !models.isEmpty else { return nil }
            return ResearchCatalogGroup(id: id, name: name, models: models)
        }
    }

    private func save(_ patch: [String: JSON]) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            config = try await client.updateResearchConfig(patch)
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

// A returned catalog belongs to one draft route, a connection result to one
// route AND model. Tokens must not retain a key or compare only the final text
// of fields (switching A → B → A must not revive a request made under A).
struct ResearchProfileProbes {
    private(set) var models: [String]
    private(set) var fetchError: String?
    private(set) var testStatus: (ok: Bool, text: String)?
    private var listing: UUID?
    private var checking: UUID?

    init(models: [String]) { self.models = models }

    var fetchingModels: Bool { listing != nil }
    var testing: Bool { checking != nil }

    mutating func routeChanged() { self = Self(models: []) }

    mutating func modelChanged() {
        checking = nil
        testStatus = nil
    }

    mutating func beginListing() -> UUID? {
        guard !fetchingModels else { return nil }
        listing = UUID()
        fetchError = nil
        return listing
    }

    @discardableResult
    mutating func finishListing(_ request: UUID, models: [String]? = nil, error: String? = nil) -> Bool {
        guard listing == request else { return false }
        listing = nil
        if let models { self.models = models }
        fetchError = error
        return true
    }

    mutating func beginTesting() -> UUID? {
        guard !testing else { return nil }
        checking = UUID()
        testStatus = nil
        return checking
    }

    mutating func finishTesting(_ request: UUID, ok: Bool, text: String) {
        guard checking == request else { return }
        checking = nil
        testStatus = (ok, text)
    }
}

private struct ResearchAPIProfileSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    let existing: ResearchAPIProfile?
    let onSaved: (ResearchConfig) -> Void

    @State private var name: String
    @State private var api: String
    @State private var baseURL: String
    @State private var apiKey = ""
    @State private var model: String
    @State private var probes: ResearchProfileProbes
    @State private var saving = false

    private var client: LearningClient { LearningClient(engine: app.client) }

    init(existing: ResearchAPIProfile?, onSaved: @escaping (ResearchConfig) -> Void) {
        self.existing = existing
        self.onSaved = onSaved
        _name = State(initialValue: existing?.name ?? "")
        _api = State(initialValue: existing?.api ?? "openai-completions")
        _baseURL = State(initialValue: existing?.baseURL ?? "")
        _model = State(initialValue: existing?.model ?? "")
        _probes = State(initialValue: ResearchProfileProbes(models: existing?.models ?? []))
    }

    private var trimmedURL: String { baseURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedModel: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                Section("接口信息") {
                    TextField("配置名称（如：官方 DeepSeek / 中转站）", text: $name)
                    Picker("接口协议", selection: field($api)) {
                        Text("OpenAI 兼容").tag("openai-completions")
                        Text("OpenAI Responses").tag("openai-responses")
                        Text("Anthropic Messages").tag("anthropic-messages")
                        Text("Google Gemini").tag("google-generative-ai")
                    }
                    TextField("API 地址（如 https://api.deepseek.com/v1）", text: field($baseURL))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField(existing?.hasKey == true ? "API Key（已保存，留空保持不变）" : "API Key", text: field($apiKey))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if existing?.requiresKeyConfirmation == true {
                        Text("已保留原配置。请先核对 API 地址，再在上方重新输入该服务的 API Key 并保存。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .groupedRow()

                Section {
                    Button {
                        Task { await fetchModels() }
                    } label: {
                        HStack {
                            Label("读取 API 模型列表", systemImage: "arrow.clockwise")
                            Spacer()
                            if probes.fetchingModels { ProgressView() }
                        }
                    }
                    .disabled(probes.fetchingModels || trimmedURL.isEmpty)

                    if let fetchError = probes.fetchError {
                        Text(verbatim: fetchError).font(.footnote).foregroundStyle(.red)
                    }

                    if !probes.models.isEmpty {
                        NavigationLink {
                            ResearchModelPickerPage(models: probes.models, selected: field($model, modelOnly: true))
                        } label: {
                            LabeledContent("从列表选择模型") {
                                Text(verbatim: trimmedModel.isEmpty ? "共 \(probes.models.count) 个模型" : trimmedModel)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    TextField("模型 ID（可从上方选择或手动填写）", text: field($model, modelOnly: true))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("研究模型")
                } footer: {
                    if !probes.models.isEmpty {
                        Text("已从接口读取 \(probes.models.count) 个可用模型，随时可进来重新拉取并切换。")
                    } else {
                        Text("填好 API 地址和 Key 后点「读取 API 模型列表」，即可自动获取该中转/官方支持的全部真实模型 ID。")
                    }
                }
                .groupedRow()

                Section {
                    Button {
                        Task { await testConnection() }
                    } label: {
                        HStack {
                            Label("测试连通", systemImage: "bolt.horizontal")
                            Spacer()
                            if probes.testing { ProgressView() }
                        }
                    }
                    .disabled(probes.testing || trimmedURL.isEmpty || trimmedModel.isEmpty)

                    if let testStatus = probes.testStatus {
                        Text(verbatim: testStatus.text)
                            .font(.footnote)
                            .foregroundStyle(testStatus.ok ? Color.green : Color.red)
                    }
                }
                .groupedRow()
            }
            .groupedList()
            .navigationTitle(existing == nil ? "添加研究 API" : "编辑研究 API")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await saveProfile() } }
                        .disabled(saving || trimmedURL.isEmpty || trimmedModel.isEmpty)
                }
            }
        }
    }

    private func buildRequestParams(includeModel: Bool) -> [String: JSON] {
        var params: [String: JSON] = [
            "api": .string(api),
            "baseURL": .string(trimmedURL),
        ]
        if let existing { params["profileId"] = .string(existing.id) }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { params["apiKey"] = .string(key) }
        if includeModel { params["model"] = .string(trimmedModel) }
        return params
    }

    private func field(_ value: Binding<String>, modelOnly: Bool = false) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: { next in
            guard next != value.wrappedValue else { return }
            if modelOnly { probes.modelChanged() } else { probes.routeChanged() }
            value.wrappedValue = next
        })
    }

    private func fetchModels() async {
        guard let request = probes.beginListing() else { return }
        do {
            let reply = try await client.fetchResearchModels(buildRequestParams(includeModel: false))
            let warning = reply.models.isEmpty ? "接口返回成功，但模型列表为空，可手动填写模型 ID。" : nil
            guard probes.finishListing(request, models: reply.models, error: warning) else { return }
            if trimmedModel.isEmpty, let first = reply.models.first { model = first }
        } catch {
            probes.finishListing(request, error: error.localizedDescription)
        }
    }

    private func testConnection() async {
        guard let request = probes.beginTesting() else { return }
        do {
            let reply = try await client.testResearchAPI(buildRequestParams(includeModel: true))
            probes.finishTesting(request, ok: true, text: "连接成功（\(reply.latencyMs) ms）：\(reply.reply)")
        } catch {
            probes.finishTesting(request, ok: false, text: error.localizedDescription)
        }
    }

    private func saveProfile() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        var profile: [String: JSON] = [
            "name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines)),
            "api": .string(api),
            "baseURL": .string(trimmedURL),
            "model": .string(trimmedModel),
            "models": .array(probes.models.map { .string($0) }),
        ]
        if let existing { profile["id"] = .string(existing.id) }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { profile["apiKey"] = .string(key) }
        do {
            let updated = try await client.updateResearchConfig([
                "upsertProfile": .object(profile),
                "modelMode": .string("custom"),
            ])
            onSaved(updated)
            dismiss()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

private struct ResearchModelPickerPage: View {
    @Environment(\.dismiss) private var dismiss
    let models: [String]
    @Binding var selected: String
    @State private var query = ""

    private var filtered: [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return models }
        return models.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        List {
            ForEach(filtered, id: \.self) { id in
                Button {
                    selected = id
                    dismiss()
                } label: {
                    HStack {
                        Text(verbatim: id).foregroundStyle(Palette.ink)
                        Spacer()
                        if id == selected {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                }
            }
        }
        .groupedList()
        .searchable(text: $query, prompt: "搜索模型 ID")
        .navigationTitle("选择模型（\(models.count)）")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ResearchSearchConfigPage: View {
    @Environment(AppModel.self) private var app
    @Binding var config: ResearchConfig?
    @State private var keyInput = ""
    @State private var busy = false

    private var client: LearningClient { LearningClient(engine: app.client) }
    private var mode: String { config?.searchMode ?? "auto" }
    private var needsDedicatedKey: Bool { ["bocha", "tavily", "brave", "exa"].contains(mode) }
    private var keyConfigured: Bool { config?.searchKeys[mode] == true }

    var body: some View {
        List {
            Section {
                Picker("搜索方式", selection: Binding(
                    get: { mode },
                    set: { next in
                        keyInput = ""
                        Task { await update(["searchMode": .string(next)]) }
                    }
                )) {
                    Text("自动（推荐）").tag("auto")
                    Text("应用全局网页搜索").tag("app-web")
                    Text("博查 Bocha（中文推荐）").tag("bocha")
                    Text("Tavily").tag("tavily")
                    Text("Brave Search").tag("brave")
                    Text("Exa").tag("exa")
                }
                .disabled(busy || config == nil)
            } footer: {
                Text("「自动」会优先尝试深度研究当前 API 自带的原生搜索，再回退到全局搜索与改进后的无 Key 兜底。如果中转不支持原生搜索，推荐选「博查 Bocha」或「Tavily」填一个独立搜索 Key，最稳。")
            }
            .groupedRow()

            if needsDedicatedKey {
                Section {
                    LabeledContent("密钥状态") {
                        Text(keyConfigured ? "已配置" : "未配置")
                            .foregroundStyle(keyConfigured ? Color.secondary : Color.orange)
                    }
                    SecureField("输入 \(ResearchText.searchMode(mode)) API Key", text: $keyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("保存密钥") {
                        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !key.isEmpty else { return }
                        Task {
                            let ok = await update([
                                "searchMode": .string(mode),
                                "searchApiKey": .object(["provider": .string(mode), "apiKey": .string(key)]),
                            ])
                            if ok {
                                keyInput = ""
                                app.showToast("搜索密钥已保存")
                            }
                        }
                    }
                    .disabled(busy || keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if keyConfigured {
                        Button("清除密钥", role: .destructive) {
                            Task {
                                let ok = await update([
                                    "searchApiKey": .object(["provider": .string(mode), "clear": .bool(true)]),
                                ])
                                if ok { app.showToast("已清除搜索密钥") }
                            }
                        }
                        .disabled(busy)
                    }
                } header: {
                    Text("\(ResearchText.searchMode(mode)) 密钥")
                }
                .groupedRow()
            }
        }
        .groupedList()
        .navigationTitle("研究搜索方式")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if config == nil, let loaded = try? await client.researchConfig() { config = loaded }
        }
    }

    @discardableResult
    private func update(_ patch: [String: JSON]) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            config = try await client.updateResearchConfig(patch)
            return true
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
            return false
        }
    }
}
