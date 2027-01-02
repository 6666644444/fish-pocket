import SwiftUI
import UniformTypeIdentifiers
import WebKit

// DeepTutor native SwiftUI surfaces:
// 1. Mastery Paths (DAG knowledge graph with prerequisites, progress bars & manual status updates)
// 2. Interactive Visual Teaching Artifacts (HTML / SVG / Mermaid / Chart rendered in WKWebView)
// 3. Notebook flashcards & Anki (.txt) export

private func studyItemError(_ error: Error) -> String {
    if let error = error as? LearningError, ["conflict", "not-found"].contains(error.kind) {
        return String(localized: "学习内容已变化，请返回列表核对后重试。")
    }
    return error.localizedDescription
}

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
                            MasteryPathDetailPage(path: item)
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
            try await client.deleteMasteryPath(item)
        } catch {
            app.showToast(studyItemError(error), tone: .warning)
        }
        await load()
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
    let path: MasteryPathSummary
    @State private var request: UUID?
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
                        MasteryNodeRow(node: node, updating: updating || request != nil) { nextStatus, score in
                            Task { await updateNode(node, in: detail, status: nextStatus, score: score) }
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
        .navigationTitle(detail?.title ?? path.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        guard !updating else { return }
        let ticket = UUID()
        request = ticket
        defer { if request == ticket { request = nil } }
        do {
            let current = try await client.masteryPath(path)
            guard request == ticket, !Task.isCancelled else { return }
            detail = current
            loadError = nil
        } catch {
            guard request == ticket, !Task.isCancelled else { return }
            detail = nil
            loadError = studyItemError(error)
        }
    }

    private func updateNode(_ node: MasteryNode, in displayed: MasteryPathDetail, status: String, score: Double) async {
        guard !updating, request == nil, detail?.editRevision == displayed.editRevision else { return }
        updating = true
        do {
            detail = try await client.updateMasteryNode(in: displayed, ordinal: node.ordinal, status: status, masteryScore: score)
            updating = false
            Haptics.select()
        } catch {
            updating = false
            app.showToast(studyItemError(error), tone: .warning)
            await load()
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
                .disabled(updating || node.status == "locked")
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
    @State private var pages = LearningPages<LearningVisual>()
    @State private var opened: LearningVisual?
    @State private var opening: UUID?

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        List {
            Section {
                if !pages.loaded {
                    ProgressView().frame(maxWidth: .infinity)
                } else if pages.rows.isEmpty && pages.error == nil {
                    Text("还没有交互可视化图表。在学习对话里让 Bot「画个示意图 / 流程图 / 交互函数图」，生成的作品会保存在这里，随时点开交互查看。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(pages.rows) { item in
                        Button { Task { await open(item) } } label: {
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
                LearningPageFooter(pages: pages) { more in await load(more: more) }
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

    private func load(more: Bool = false) async {
        await pages.load(more: more) { offset, limit in
            LearningBatch(try await client.visuals(offset: offset, limit: limit))
        }
    }

    private func open(_ item: LearningVisual) async {
        let ticket = UUID()
        opening = ticket
        defer { if opening == ticket { opening = nil } }
        do {
            let result = try await client.visual(item)
            guard opening == ticket, !Task.isCancelled, pages.rows.contains(item),
                  result.id == item.id, result.editRevision == item.editRevision else { return }
            opened = result
        } catch {
            guard opening == ticket, !Task.isCancelled else { return }
            app.showToast(studyItemError(error), tone: .warning)
            await load()
        }
    }

    private func delete(_ item: LearningVisual) async {
        opening = nil
        Haptics.firm()
        do {
            try await client.deleteVisual(item)
        } catch {
            app.showToast(studyItemError(error), tone: .warning)
        }
        await load()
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
                    Button { presentShareSheet([htmlDocument]) } label: { Image(systemName: "square.and.arrow.up") }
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

/// File export keeps the exact UTF-8 payload and lets the system write the
/// user's selected destination without keeping a second copy in the app.
struct AnkiTextDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let data: Data

    init(_ export: AnkiExport) { data = Data(export.text.utf8) }
    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = contents
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct NotebookFlashcardsPage: View {
    @Environment(AppModel.self) private var app
    let notebook: LearningNotebook
    @State private var deck: LearningDeck?
    @State private var request: UUID?
    @State private var visible = false
    @State private var working = false
    @State private var flippedIds: Set<Int> = []
    @State private var loaded = false
    @State private var loadError: String?
    @State private var adding = false
    @State private var newFront = ""
    @State private var newBack = ""
    @State private var newTags = ""
    @State private var document: AnkiTextDocument?
    @State private var exporting = false

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        List {
            if let deck, !deck.items.isEmpty {
                Section {
                    Menu {
                        Button { Task { await export(deck, save: true) } } label: {
                            Label("存储到“文件”", systemImage: "folder")
                        }
                        Button { Task { await export(deck, save: false) } } label: {
                            Label("分享文本", systemImage: "square.and.arrow.up")
                        }
                    } label: {
                        Label("导出 Anki 闪卡（\(deck.items.count) 张 · .txt）", systemImage: "square.and.arrow.up")
                    }
                } footer: {
                    Text("选择「存储到“文件”」保存 UTF-8 文本文件。用 Anki 导入时，请保留制表符分隔与 HTML 格式。")
                }
            }

            Section {
                if !loaded {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.red)
                } else if deck?.items.isEmpty ?? true {
                    Text("还没有闪卡。点右上角 + 手动创建，或在学习对话里让 Bot 从笔记自动提炼闪卡。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if let deck {
                    ForEach(deck.items) { card in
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
                            Button("删除", role: .destructive) { Task { await delete(card, from: deck) } }
                        }
                    }
                }
            } header: {
                Text("闪卡列表（轻点翻面）")
            }
        }
        .disabled(working || request != nil)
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
                .disabled(working || request != nil || deck == nil)
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                      defaultFilename: "Anki-\(notebook.id).txt") { result in
            document = nil
            switch result {
            case .success: Haptics.success()
            case .failure(let error): app.showToast(error.localizedDescription, tone: .warning)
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
                .disabled(working)
                .interactiveDismissDisabled(working)
                .navigationTitle("新建闪卡")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { adding = false }.disabled(working) }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") { Task { await create() } }
                            .disabled(working || request != nil || newFront.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newBack.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        guard !working else { return }
        let ticket = UUID()
        request = ticket
        defer { if request == ticket { request = nil } }
        do {
            let current = try await client.flashcards(in: notebook)
            guard request == ticket, !Task.isCancelled else { return }
            if current.revision != deck?.revision { flippedIds.removeAll() }
            deck = current
            loadError = nil
        } catch {
            guard request == ticket, !Task.isCancelled else { return }
            deck = nil
            loadError = studyItemError(error)
        }
        loaded = true
    }

    private func create() async {
        let f = newFront.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = newBack.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working, request == nil, !f.isEmpty, !b.isEmpty else { return }
        working = true
        do {
            _ = try await client.createFlashcard(in: notebook, front: f, back: b, tags: newTags)
            adding = false
            Haptics.select()
        } catch {
            app.showToast(studyItemError(error), tone: .warning)
        }
        working = false
        await load()
    }

    private func delete(_ card: LearningFlashcard, from displayed: LearningDeck) async {
        guard !working, request == nil, deck?.revision == displayed.revision else { return }
        working = true
        Haptics.firm()
        do {
            try await client.deleteFlashcard(card, in: notebook, deck: displayed)
        } catch {
            app.showToast(studyItemError(error), tone: .warning)
        }
        working = false
        await load()
    }

    private func export(_ displayed: LearningDeck, save: Bool) async {
        guard !working, request == nil, deck?.revision == displayed.revision else { return }
        working = true
        do {
            let file = try await client.exportAnki(in: notebook, deck: displayed)
            working = false
            guard !Task.isCancelled, visible, displayed.revision == deck?.revision else { return }
            if save {
                document = AnkiTextDocument(file)
                exporting = true
            } else {
                presentShareSheet([file.text])
            }
        } catch {
            working = false
            app.showToast(studyItemError(error), tone: .warning)
            await load()
        }
    }
}
