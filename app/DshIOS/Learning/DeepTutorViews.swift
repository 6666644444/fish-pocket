import SwiftUI
import WebKit

// DeepTutor native SwiftUI surfaces:
// 1. Mastery Paths (DAG knowledge graph with prerequisites, progress bars & manual status updates)
// 2. Interactive Visual Teaching Artifacts (HTML / SVG / Mermaid / Chart rendered in WKWebView)
// 3. Notebook Flashcards & one-tap Anki (.txt) export

// MARK: - Mastery Paths

struct MasteryPathsPage: View {
    @Environment(AppModel.self) private var app
    @State private var paths: [MasteryPathSummary] = []
    @State private var loaded = false
    @State private var loadError: String?
    @State private var deleting: MasteryPathSummary?

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        List {
            Section {
                if !loaded {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.red)
                } else if paths.isEmpty {
                    Text("还没有掌握路径。把 Bot 切换到「掌握路径」模式，说出你想系统掌握的主题，Bot 会自动拆解知识依赖图并跟踪你的进度。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(paths) { item in
                        NavigationLink {
                            MasteryPathDetailPage(pathId: item.id, initialTitle: item.title)
                        } label: {
                            MasteryPathRow(item: item)
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) { deleting = item }
                        }
                    }
                }
            } footer: {
                Text("每个节点只有在全部前置知识点掌握后才会解锁。你既可以让 Bot 一步步带你通关，也可以在详情页手动更新掌握状态。")
            }
        }
        .groupedList()
        .navigationTitle("掌握度路径")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "删除这条掌握路径？",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { item in
            Button("删除「\(item.title)」", role: .destructive) { Task { await delete(item) } }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            paths = try await client.masteryPaths()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
        loaded = true
    }

    private func delete(_ item: MasteryPathSummary) async {
        Haptics.firm()
        do {
            try await client.deleteMasteryPath(item.id)
            paths.removeAll { $0.id == item.id }
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

private struct MasteryPathRow: View {
    let item: MasteryPathSummary

    private var fraction: Double {
        item.totalNodes > 0 ? Double(item.masteredNodes) / Double(item.totalNodes) : 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.title).font(.headline).lineLimit(1)
                Spacer()
                Text("\(item.masteredNodes)/\(item.totalNodes)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(item.status == "completed" ? .green : .secondary)
            }
            if !item.goal.isEmpty {
                Text(item.goal).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            ProgressView(value: fraction)
                .tint(item.status == "completed" ? .green : .accentColor)
        }
        .padding(.vertical, 2)
    }
}

struct MasteryPathDetailPage: View {
    @Environment(AppModel.self) private var app
    let pathId: Int
    let initialTitle: String
    @State private var detail: MasteryPathDetail?
    @State private var loadError: String?
    @State private var updating = false

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        List {
            if let detail {
                Section {
                    if !detail.goal.isEmpty {
                        Text(detail.goal).font(.callout)
                    }
                    let ratio = detail.totalNodes > 0 ? Double(detail.masteredNodes) / Double(detail.totalNodes) : 0
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("总掌握进度")
                            Spacer()
                            Text("\(detail.masteredNodes)/\(detail.totalNodes) 节点（\(Int((ratio * 100).rounded()))%）")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: ratio)
                            .tint(detail.status == "completed" ? .green : .accentColor)
                    }
                } header: {
                    Text("学习目标")
                }

                Section {
                    ForEach(detail.nodes) { node in
                        MasteryNodeRow(node: node, updating: updating) { nextStatus, score in
                            Task { await updateNode(node, status: nextStatus, score: score) }
                        }
                    }
                } header: {
                    Text("知识节点（按依赖顺序）")
                } footer: {
                    Text("点击节点右侧菜单可切换状态；标记为「已掌握」后，依赖它的后续节点会自动解锁。")
                }
            } else if let loadError {
                Text(loadError).font(.footnote).foregroundStyle(.red)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .groupedList()
        .navigationTitle(detail?.title ?? initialTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            detail = try await client.masteryPath(pathId)
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func updateNode(_ node: MasteryNode, status: String, score: Double) async {
        updating = true
        defer { updating = false }
        do {
            detail = try await client.updateMasteryNode(pathId: pathId, ordinal: node.ordinal, status: status, masteryScore: score)
            Haptics.select()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

private struct MasteryNodeRow: View {
    let node: MasteryNode
    let updating: Bool
    let onUpdate: (String, Double) -> Void

    private var iconName: String {
        switch node.status {
        case "mastered": "checkmark.circle.fill"
        case "learning": "bolt.circle.fill"
        case "available": "circle"
        default: "lock.fill"
        }
    }

    private var iconColor: Color {
        switch node.status {
        case "mastered": .green
        case "learning": .orange
        case "available": .accentColor
        default: .secondary
        }
    }

    private var statusText: String {
        switch node.status {
        case "mastered": "已掌握"
        case "learning": "学习中"
        case "available": "已解锁"
        default: "未解锁"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: iconName)
                    .foregroundStyle(iconColor)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(node.ordinal). \(node.title)").font(.subheadline.weight(.medium))
                    if !node.description.isEmpty {
                        Text(node.description).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Text(statusText).foregroundStyle(iconColor)
                        if node.masteryScore > 0 {
                            Text("掌握度 \(Int((node.masteryScore * 100).rounded()))%")
                        }
                        if !node.prerequisites.isEmpty {
                            Text("前置：\(node.prerequisites.map { "#\($0)" }.joined(separator: ", "))")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button("标记为学习中", systemImage: "bolt.circle") { onUpdate("learning", max(node.masteryScore, 0.5)) }
                    Button("标记为已掌握", systemImage: "checkmark.circle") { onUpdate("mastered", 1.0) }
                    Button("重置为已解锁", systemImage: "arrow.uturn.backward") { onUpdate("available", 0.0) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .disabled(updating)
            }
            if !node.evidence.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(node.evidence.suffix(3).enumerated()), id: \.offset) { _, line in
                        Text("· \(line)").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 26)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Interactive Visuals

struct LearningVisualsPage: View {
    @Environment(AppModel.self) private var app
    @State private var visuals: [LearningVisual] = []
    @State private var loaded = false
    @State private var loadError: String?
    @State private var opened: LearningVisual?

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        List {
            Section {
                if !loaded {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.red)
                } else if visuals.isEmpty {
                    Text("还没有交互可视化图表。在学习对话里让 Bot「画个示意图 / 流程图 / 交互函数图」，生成的作品会保存在这里，随时点开交互查看。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(visuals) { item in
                        Button { Task { await open(item.id) } } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Label(item.title, systemImage: icon(item.kind)).foregroundStyle(.primary)
                                    Spacer()
                                    Text(item.kind.uppercased())
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                if !item.summary.isEmpty {
                                    Text(item.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) { Task { await delete(item) } }
                        }
                    }
                }
            } footer: {
                Text("支持原生交互式 HTML/Canvas、SVG 矢量图、Mermaid 流程图与统计图表。")
            }
        }
        .groupedList()
        .navigationTitle("交互可视化")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $opened) { visual in
            NavigationStack { LearningVisualViewerPage(visual: visual) }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func icon(_ kind: String) -> String {
        switch kind {
        case "svg": "scribble.variable"
        case "mermaid": "point.3.connected.trianglepath.dotted"
        case "chart": "chart.xyaxis.line"
        default: "sparkles.rectangle.stack"
        }
    }

    private func load() async {
        do {
            visuals = try await client.visuals()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
        loaded = true
    }

    private func open(_ id: Int) async {
        do {
            opened = try await client.visual(id)
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func delete(_ item: LearningVisual) async {
        Haptics.firm()
        do {
            try await client.deleteVisual(item.id)
            visuals.removeAll { $0.id == item.id }
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

struct LearningVisualViewerPage: View {
    @Environment(\.dismiss) private var dismiss
    let visual: LearningVisual

    private var htmlDocument: String {
        let code = visual.code ?? ""
        switch visual.kind {
        case "html":
            if code.lowercased().contains("<html") { return code }
            return wrapHTML(body: code)
        case "svg":
            return wrapHTML(body: "<div class=\"center\">\(code)</div>")
        case "mermaid":
            let escaped = escapeHTML(code)
            return wrapHTML(
                headExtra: "<script src=\"https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js\"></script>",
                body: """
                <div class="mermaid">\(escaped)</div>
                <pre id="fallback" style="display:none">\(escaped)</pre>
                <script>
                  if (window.mermaid) {
                    mermaid.initialize({ startOnLoad: true, theme: window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'default' });
                  } else {
                    document.querySelector('.mermaid').style.display = 'none';
                    document.getElementById('fallback').style.display = 'block';
                  }
                </script>
                """
            )
        case "chart":
            let escaped = escapeHTML(code)
            return wrapHTML(
                headExtra: "<script src=\"https://cdn.jsdelivr.net/npm/chart.js@4/dist/chart.umd.min.js\"></script>",
                body: """
                <div style="width:100%;max-width:680px;margin:0 auto;"><canvas id="c"></canvas></div>
                <pre id="fallback" style="display:none">\(escaped)</pre>
                <script>
                  try {
                    const cfg = JSON.parse(document.getElementById('fallback').textContent);
                    if (window.Chart) { new Chart(document.getElementById('c'), cfg); }
                    else { document.getElementById('fallback').style.display = 'block'; }
                  } catch (e) {
                    document.getElementById('fallback').style.display = 'block';
                  }
                </script>
                """
            )
        default:
            return wrapHTML(body: "<pre>\(escapeHTML(code))</pre>")
        }
    }

    var body: some View {
        LearningVisualWebView(html: htmlDocument)
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(visual.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: htmlDocument) { Image(systemName: "square.and.arrow.up") }
                }
            }
    }

    private func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private func wrapHTML(headExtra: String = "", body: String) -> String {
        """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1.0">
          \(headExtra)
          <style>
            :root { color-scheme: light dark; }
            body {
              margin: 0; padding: 16px;
              font-family: -apple-system, BlinkMacSystemFont, sans-serif;
              background: transparent;
            }
            .center { display: flex; justify-content: center; align-items: center; min-height: 70vh; }
            svg { max-width: 100%; height: auto; }
            pre { white-space: pre-wrap; word-break: break-word; font-size: 13px; padding: 12px; border-radius: 10px; background: rgba(128,128,128,0.12); }
          </style>
        </head>
        <body>\(body)</body>
        </html>
        """
    }
}

private struct LearningVisualWebView: UIViewRepresentable {
    let html: String

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.loadHTMLString(html, baseURL: nil)
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Notebook Flashcards & Anki Export

struct NotebookFlashcardsPage: View {
    @Environment(AppModel.self) private var app
    let notebook: LearningNotebook
    @State private var cards: [LearningFlashcard] = []
    @State private var flippedIds: Set<Int> = []
    @State private var loaded = false
    @State private var loadError: String?
    @State private var adding = false
    @State private var newFront = ""
    @State private var newBack = ""
    @State private var newTags = ""
    @State private var ankiText: String?

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        List {
            if let ankiText, !cards.isEmpty {
                Section {
                    ShareLink(
                        item: ankiText,
                        preview: SharePreview("\(notebook.title) - Anki 牌组.txt")
                    ) {
                        Label("导出 Anki 闪卡（\(cards.count) 张 · .txt）", systemImage: "square.and.arrow.up")
                    }
                } footer: {
                    Text("导出格式兼容 Anki 桌面端与 AnkiMobile（Tab 分隔 + HTML + #deck 牌组头）。")
                }
            }

            Section {
                if !loaded {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.red)
                } else if cards.isEmpty {
                    Text("还没有闪卡。点右上角 + 手动创建，或在学习对话里让 Bot 从笔记自动提炼闪卡。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(cards) { card in
                        let flipped = flippedIds.contains(card.id)
                        Button {
                            withAnimation(.snappy(duration: 0.2)) {
                                if flipped { flippedIds.remove(card.id) } else { flippedIds.insert(card.id) }
                            }
                            Haptics.select()
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(flipped ? "背面 · 答案" : "正面 · 提问")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(flipped ? Color.green : Color.accentColor)
                                    Spacer()
                                    if !card.tags.isEmpty {
                                        Text(card.tags).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                Text(flipped ? card.back : card.front)
                                    .font(.callout)
                                    .foregroundStyle(.primary)
                                Text(flipped ? "轻点翻回正面" : "轻点查看背面答案")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 4)
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) { Task { await delete(card) } }
                        }
                    }
                }
            } header: {
                Text("闪卡列表（轻点翻面）")
            }
        }
        .groupedList()
        .navigationTitle("\(notebook.title) · 闪卡")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    newFront = ""; newBack = ""; newTags = ""; adding = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新建闪卡")
            }
        }
        .sheet(isPresented: $adding) {
            NavigationStack {
                Form {
                    Section("正面（问题 / 概念）") {
                        TextEditor(text: $newFront).frame(minHeight: 80)
                    }
                    Section("背面（答案 / 解释）") {
                        TextEditor(text: $newBack).frame(minHeight: 110)
                    }
                    Section("标签（可选，空格分隔）") {
                        TextField("例如：微积分 高频考点", text: $newTags)
                    }
                }
                .navigationTitle("新建闪卡")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { adding = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") { Task { await create() } }
                            .disabled(newFront.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newBack.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            cards = try await client.flashcards(in: notebook.id)
            loadError = nil
            ankiText = (try? await client.exportAnki(notebookId: notebook.id))?.text
        } catch {
            loadError = error.localizedDescription
        }
        loaded = true
    }

    private func create() async {
        let f = newFront.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = newBack.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !f.isEmpty, !b.isEmpty else { return }
        do {
            _ = try await client.createFlashcard(in: notebook.id, front: f, back: b, tags: newTags)
            adding = false
            Haptics.select()
            await load()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func delete(_ card: LearningFlashcard) async {
        Haptics.firm()
        do {
            try await client.deleteFlashcard(card.id)
            cards.removeAll { $0.id == card.id }
            ankiText = (try? await client.exportAnki(notebookId: notebook.id))?.text
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}
