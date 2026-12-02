import SwiftUI

/// The model list, one card per line (the provider a model is reached through), so the same
/// model on two lines stays two choices that can be told apart. The search ranks models by the
/// fuzzy subsequence match and keeps a line whose name matches whole. A model and its reasoning
/// level are picked in one go, as in the old menu: tapping a model with levels opens them under
/// it (the current model's are open from the start), and a level closes the list.
///
/// Fish Pocket's line comes first and is drawn like every other line; only its check takes the
/// spot colour. Before signing in (in builds with the service) it holds the row that leads there.
/// It is a page of the ＋ tray and, wrapped in `ModelSearchSheet`, the sheet of a conversation's top
/// bar and title menu; with no conversation (`CatalogModelPage`) it picks the default new sessions
/// start on (模型设置) or a Bot's model (its page, its chat's menu).
struct ModelSearchList: View {
    /// What a pick changes.
    enum Target {
        /// A conversation's model. As on the web, the engine saves it as the default too.
        case session(SessionModel)
        /// The default new sessions start on (`agent-default-model`), with no conversation.
        case newSessions
        /// A Bot's model and level, saved on the Bot (`provider/model` refs, as ds-bot names them).
        case bot(String)
    }

    let target: Target
    let context: ComposerContext
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var unfolded: Set<String> = []
    /// The model whose levels are open; nil for the current one.
    @State private var opened: String?

    /// A line with more models than this shows that many until 显示全部 is tapped.
    private static let folded = 3

    init(model: SessionModel, context: ComposerContext) {
        self.target = .session(model)
        self.context = context
    }

    init(target: Target, context: ComposerContext) {
        self.target = target
        self.context = context
    }

    private struct Line: Identifiable {
        let id: String
        let name: String
        let models: [ModelChoice]
        let failure: String?
        var isFishPocket: Bool { id == FishPocketAPI.provider }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                let shown = visible
                ForEach(shown) { line in card(line) }
                if shown.isEmpty {
                    if context.catalogLoading {
                        ProgressView().padding(.vertical, 40)
                    } else {
                        Text(query.isEmpty ? "暂无可用模型" : "没有匹配的模型。")
                            .font(.subheadline).foregroundStyle(Palette.secondary)
                            .padding(.vertical, 40)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(Palette.background)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索模型或连接方式")
        .navigationTitle(isDefault ? String(localized: "新会话的默认模型") : String(localized: "选择模型"))
        .navigationBarTitleDisplayMode(.inline)
        // Signing in from the page pushed here comes back to the new list.
        .onChange(of: app.revision("llm/adapters-updated", "settings/document-updated", "credentials/record-updated", "credentials/reference-updated")) {
            Task { await reload() }
        }
    }

    // MARK: Lines

    /// The catalog's lines in its order (Fish Pocket first), those that failed to load with
    /// their reason, and Fish Pocket's before signing in.
    private var lines: [Line] {
        var result = context.catalog.compactMap { group -> Line? in
            let failure = context.catalogFailures.first { $0.id == group.id }?.message
            guard !group.models.isEmpty || failure != nil else { return nil }
            return Line(id: group.id, name: group.name, models: group.models, failure: failure)
        }
        for failure in context.catalogFailures where !result.contains(where: { $0.id == failure.id }) {
            result.append(Line(id: failure.id, name: failure.name, models: [], failure: failure.message))
        }
        if app.fishPocket.available, !app.fishPocket.signedIn, !result.contains(where: \.isFishPocket) {
            result.insert(Line(id: FishPocketAPI.provider, name: ComposerContext.providerName(FishPocketAPI.provider, nil), models: [], failure: nil), at: 0)
        }
        return result
    }

    /// The lines the search leaves, each with the models that match.
    private var visible: [Line] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return lines }
        return lines.compactMap { line in
            if line.name.localizedCaseInsensitiveContains(needle) { return line }
            let models = FuzzyRank.rank(line.models, query: needle) { [$0.name] }
            return models.isEmpty ? nil : Line(id: line.id, name: line.name, models: models, failure: line.failure)
        }
    }

    // MARK: A line's card

    private func card(_ line: Line) -> some View {
        let open = unfolded.contains(line.id) || !query.isEmpty
            || line.models.count <= Self.folded + 1
            || line.models.firstIndex(where: isCurrent).map { $0 >= Self.folded } == true
        let models = open ? line.models : Array(line.models.prefix(Self.folded))
        return VStack(alignment: .leading, spacing: 0) {
            header(line)
            ForEach(models) { choice in row(choice, in: line) }
            if !open {
                Button {
                    Haptics.select()
                    withAnimation(.snappy(duration: 0.2)) { _ = unfolded.insert(line.id) }
                } label: {
                    Text("显示全部 \(line.models.count) 个")
                        .font(.subheadline).foregroundStyle(Palette.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.leading, 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if line.isFishPocket && !app.fishPocket.signedIn { signIn }
        }
        .padding(.bottom, 6)
        .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func header(_ line: Line) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(line.name).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
                if let failure = line.failure {
                    Label("加载失败：\(failure)", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(Palette.secondary).lineLimit(2)
                } else if line.isFishPocket {
                    Text("包含对话、语音、打电话、生图").font(.caption).foregroundStyle(Palette.secondary)
                }
            }
            Spacer(minLength: 8)
            if line.failure != nil {
                Button("重试") { Task { await reload() } }
                    .font(.footnote)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(Palette.ink)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: A model

    @ViewBuilder
    private func row(_ choice: ModelChoice, in line: Line) -> some View {
        let current = isCurrent(choice)
        Button { tap(choice) } label: {
            HStack(spacing: 6) {
                Text(choice.name).foregroundStyle(Palette.ink).lineLimit(1)
                if ModelPicker.is1017(choice) { Badge1017() }
                Spacer(minLength: 8)
                if current {
                    Image(systemName: "checkmark").font(.body.weight(.semibold))
                        .foregroundStyle(line.isFishPocket ? Palette.spot : Palette.ink)
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
        if isOpen(choice) { levels(choice) }
    }

    /// A model's levels, as capsules under its row. The one marked is what a second tap on the
    /// row would pick: the level in force for the current model, the default for another.
    private func levels(_ choice: ModelChoice) -> some View {
        let marked = isCurrent(choice) ? (selection?.effort ?? choice.defaultEffort) : choice.defaultEffort
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text("推理").font(.caption).foregroundStyle(Palette.secondary)
                ForEach(choice.reasoningEfforts, id: \.id) { effort in
                    let on = effort.id == marked
                    Button { pick(choice, effort: effort.id) } label: {
                        Text(effort.name).font(.footnote.weight(on ? .semibold : .regular))
                            .foregroundStyle(on ? Palette.onInk : Palette.ink)
                            .padding(.horizontal, 12).frame(height: 28)
                            .background(on ? Palette.ink : Palette.background, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("推理档位 \(effort.name)"))
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(.horizontal, 14)
        }
        .padding(.bottom, 8)
        .transition(.opacity)
    }

    /// Fish Pocket before signing in: a row like a model's that pushes its account page here.
    private var signIn: some View {
        NavigationLink { FishPocketPage() } label: {
            HStack(spacing: 6) {
                Text("登录 Fish Pocket").foregroundStyle(Palette.ink)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Palette.secondary)
            }
            .padding(.leading, 14)
            .padding(.trailing, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// A model with no levels is picked at once; one with levels opens them, and a second tap on
    /// it picks it at the level marked there.
    private func tap(_ choice: ModelChoice) {
        if choice.reasoningEfforts.isEmpty {
            pick(choice, effort: nil)
        } else if isOpen(choice) {
            // The same model keeps its level; another starts at its default.
            pick(choice, effort: isCurrent(choice) ? selection?.effort : choice.defaultEffort)
        } else {
            Haptics.select()
            withAnimation(.snappy(duration: 0.2)) { opened = choice.id }
        }
    }

    private func isOpen(_ choice: ModelChoice) -> Bool {
        guard !choice.reasoningEfforts.isEmpty else { return false }
        if let opened { return opened == choice.id }
        return isCurrent(choice)
    }

    private func pick(_ choice: ModelChoice, effort: String?) {
        Haptics.select()
        let app = app
        Task { await apply(choice, effort: effort, app: app) }
        dismiss()
    }

    private func isCurrent(_ choice: ModelChoice) -> Bool {
        selection?.provider == choice.provider && selection?.model == choice.model
    }

    // MARK: Target

    private var isDefault: Bool {
        if case .newSessions = target { true } else { false }
    }

    private var selection: (provider: String, model: String, effort: String?)? {
        switch target {
        case .session(let model): context.selection(model)
        case .newSessions: context.catalogDefault
        case .bot(let id):
            app.botTeam.bot(id)?.model.flatMap { ref in
                ref.firstIndex(of: "/").map { (String(ref[..<$0]), String(ref[ref.index(after: $0)...]), app.botTeam.bot(id)?.effort) }
            }
        }
    }

    private func reload() async {
        switch target {
        case .session(let model): await context.loadCatalog(model)
        case .newSessions, .bot: await context.loadCatalog(client: app.client)
        }
    }

    /// Runs on after the list has closed, so `app` is read before, while the view is still up.
    private func apply(_ choice: ModelChoice, effort: String?, app: AppModel) async {
        switch target {
        case .session(let model):
            await model.selectModel(choice, effort: effort)
        case .newSessions:
            // What a pick in a conversation saves (`session/selectModel`), written directly.
            let ns = FishPocketEverywhere.modelNamespace, mirror = app.settings
            if !mirror.loaded { await mirror.reload() }
            var ops: [SettingsOp] = [.set(["provider"], .string(choice.provider)), .set(["model"], .string(choice.model))]
            if let effort { ops.append(.set(["reasoningEffort"], .string(effort))) }
            else if mirror.namespace(ns)?["value"].has(["reasoningEffort"]) == true { ops.append(.unset(["reasoningEffort"])) }
            do {
                _ = try await mirror.mutate(ns, ops, expectedRevision: mirror.namespace(ns)?["revision"].int)
                await context.loadCatalog(client: app.client)
            } catch {
                app.showToast(error.localizedDescription, tone: .warning)
            }
        case .bot(let id):
            guard let bot = app.botTeam.bot(id) else { return }
            await app.botTeam.update(bot, ["model": .string(choice.provider + "/" + choice.model), "effort": effort.map(JSON.string) ?? .null])
        }
    }
}

/// The list with no conversation behind it: it reads the catalog itself. 模型设置's default and a
/// Bot's page push it; `CatalogModelSheet` wraps it for a Bot chat's menu.
struct CatalogModelPage: View {
    let target: ModelSearchList.Target
    @Environment(AppModel.self) private var app
    @State private var context = ComposerContext()

    var body: some View {
        ModelSearchList(target: target, context: context)
            .task { await context.loadCatalog(client: app.client) }
    }
}

struct CatalogModelSheet: View {
    let target: ModelSearchList.Target
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            CatalogModelPage(target: target).closeButton(dismiss)
        }
        .presentationDetents([.medium, .large])
    }
}
