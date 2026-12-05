import SwiftUI
import UniformTypeIdentifiers

// Settings → 学习 → 知识库 (milestone 3): import txt, Markdown and PDFs with a text layer,
// search them with citations, and choose how vectors are made. Everything goes through
// LearningClient (engine/plugins/learning kb.*). Only system styles; nobody has looked at it
// on a device yet.

struct KnowledgeBasePage: View {
    @Environment(AppModel.self) private var app
    @State private var documents: [KnowledgeDocument] = []
    @State private var collections: [KnowledgeCollection] = []
    @State private var selectedCollectionId: Int? = nil
    @State private var status: KnowledgeStatus?
    @State private var loaded = false
    @State private var loadError: String?
    @State private var picking = false
    @State private var recognizingFormulas = false
    @State private var importing = false
    @State private var deleting: KnowledgeDocument?
    @State private var creatingCollection = false
    @State private var newCollectionName = ""

    private var client: LearningClient { LearningClient(engine: app.client) }
    private static let types: [UTType] = [.plainText, .pdf] + [
        UTType(filenameExtension: "md"),
        UTType(filenameExtension: "markdown"),
        UTType(filenameExtension: "docx"),
    ].compactMap { $0 }

    private var visibleDocuments: [KnowledgeDocument] {
        guard let selectedCollectionId else { return documents }
        return documents.filter { $0.collectionId == selectedCollectionId }
    }

    var body: some View {
        List {
            Section {
                NavigationLink { KnowledgeSearchPage(collectionId: selectedCollectionId) } label: { Label("搜索知识库", systemImage: "magnifyingglass") }
                NavigationLink { KnowledgeSettingsPage() } label: { Label("向量与检索设置", systemImage: "slider.horizontal.3") }
            } footer: {
                if let status { Text(summary(status)) }
            }
            collectionsSection
            documentsSection
        }
        .groupedList()
        .navigationTitle("知识库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if importing { ProgressView() } else {
                    Menu {
                        Button { pickFiles(recognizingFormulas: false) } label: {
                            Label("导入资料（txt / md / docx / PDF）", systemImage: "doc.badge.plus")
                        }
                        Button { pickFiles(recognizingFormulas: true) } label: {
                            Label("导入 PDF 并识别公式（MinerU 云端）", systemImage: "function")
                        }
                        Button { newCollectionName = ""; creatingCollection = true } label: { Label("新建资料分组", systemImage: "folder.badge.plus") }
                    } label: { Image(systemName: "plus") }
                    .accessibilityLabel("导入资料或新建分组")
                }
            }
        }
        .alert("新建资料分组", isPresented: $creatingCollection) {
            TextField("分组名称，如：线性代数 / 考研政治", text: $newCollectionName)
            Button("取消", role: .cancel) {}
            Button("创建") { Task { await createCollection() } }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: recognizingFormulas ? [.pdf] : Self.types, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                let useMinerU = recognizingFormulas
                Task { await importFiles(urls, recognizingFormulas: useMinerU) }
            }
        }
        .confirmationDialog(
            "删除这份资料？",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { document in
            Button("删除「\(document.title)」和它的 \(document.chunkCount) 段", role: .destructive) { Task { await delete(document) } }
        } message: { _ in
            Text("只删除知识库里的这份资料，原文件不受影响。")
        }
        .task { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder
    private var collectionsSection: some View {
        if !collections.isEmpty {
            Section("资料分组") {
                Button {
                    selectedCollectionId = nil
                } label: {
                    HStack {
                        Label("全部资料", systemImage: "tray.full").foregroundStyle(.primary)
                        Spacer()
                        Text("\(documents.count)").font(.caption).foregroundStyle(.secondary)
                        if selectedCollectionId == nil { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                ForEach(collections) { col in
                    Button {
                        selectedCollectionId = col.id
                    } label: {
                        HStack {
                            Label(col.name, systemImage: "folder").foregroundStyle(.primary)
                            Spacer()
                            Text("\(col.documentCount)").font(.caption).foregroundStyle(.secondary)
                            if selectedCollectionId == col.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) { Task { await deleteCollection(col) } }
                    }
                }
            }
        }
    }

    private var documentsSection: some View {
        Section {
            if !loaded {
                ProgressView().frame(maxWidth: .infinity)
            } else if let loadError {
                Text(loadError).font(.footnote).foregroundStyle(.red)
            } else if visibleDocuments.isEmpty {
                Text("还没有资料。点右上角的 + 导入 txt、Markdown、DOCX 或 PDF（扫描件自动离线 OCR）。").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(visibleDocuments) { document in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Label(document.title, systemImage: icon(document.kind))
                            if document.kind == "ocr" {
                                Text("离线 OCR")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        Text("\(document.chunkCount) 段 · \(document.chars) 字").font(.caption).foregroundStyle(.secondary)
                        if document.embeddingStatus == "unavailable" {
                            Text("这台设备没有这种语言的句向量，只能按关键词检索").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions { Button("删除", role: .destructive) { deleting = document } }
                }
            }
        } header: {
            Text(selectedCollectionId.flatMap { id in collections.first { $0.id == id }?.name } ?? "资料")
        } footer: {
            Text("支持 txt、Markdown、Word（.docx）与 PDF；无文字层的扫描件 PDF 会自动使用本机 Apple Vision 离线识别文字。资料只保存在这台设备的学习库里。")
        }
    }

    private func icon(_ kind: String) -> String {
        switch kind {
        case "pdf": "doc.richtext"
        case "ocr": "text.viewfinder"
        case "docx": "doc.text"
        case "md": "number"
        default: "doc.plaintext"
        }
    }

    private func summary(_ status: KnowledgeStatus) -> String {
        let vectors = status.vectors.models.map { "\($0.model)：\($0.chunks)/\(status.vectors.chunks)" }.joined(separator: "，")
        return vectors.isEmpty
            ? String(localized: "共 \(status.vectors.chunks) 段，目前只按关键词检索。")
            : String(localized: "共 \(status.vectors.chunks) 段。已建向量：\(vectors)")
    }

    private func load() async {
        do {
            documents = try await client.documents()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
        loaded = true
        if let cols = try? await client.knowledgeCollections() { collections = cols }
        status = try? await client.knowledgeStatus()
    }

    private func createCollection() async {
        let name = newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            let created = try await client.createKnowledgeCollection(name: name)
            collections.insert(created, at: 0)
            selectedCollectionId = created.id
            Haptics.select()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func deleteCollection(_ col: KnowledgeCollection) async {
        do {
            try await client.deleteKnowledgeCollection(col.id)
            collections.removeAll { $0.id == col.id }
            if selectedCollectionId == col.id { selectedCollectionId = nil }
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func pickFiles(recognizingFormulas: Bool) {
        self.recognizingFormulas = recognizingFormulas
        picking = true
    }

    private func importFiles(_ urls: [URL], recognizingFormulas: Bool) async {
        importing = true
        defer { importing = false }
        var added = 0
        var missingPages: [String] = []
        var localFallbacks: [String] = []
        let targetCol = selectedCollectionId
        for url in urls {
            do {
                let sourceName = url.lastPathComponent
                var fellBack = false
                if recognizingFormulas && KnowledgeFiles.kind(of: sourceName) == "pdf" {
                    let markdown: String?
                    do {
                        let pdf = try await Task.detached(priority: .userInitiated) { try MinerUPDF.read(url) }.value
                        try Task.checkCancellation()
                        markdown = try await MinerUPDF.markdown(from: pdf)
                    } catch {
                        try Task.checkCancellation()
                        markdown = nil
                        fellBack = true
                    }
                    if let markdown {
                        try Task.checkCancellation()
                        _ = try await client.importDocument(title: (sourceName as NSString).deletingPathExtension, kind: "pdf",
                                                            text: markdown, sourceName: sourceName, collectionId: targetCol, markdown: true)
                        added += 1
                        continue
                    }
                }
                let read = Task.detached(priority: .userInitiated) {
                    try KnowledgeFiles.read(url)
                }
                let file = try await withTaskCancellationHandler {
                    try await read.value
                } onCancel: {
                    read.cancel()
                }
                try Task.checkCancellation()
                _ = try await client.importDocument(title: file.title, kind: file.kind, text: file.text, sourceName: sourceName, collectionId: targetCol)
                added += 1
                if fellBack { localFallbacks.append(sourceName) }
                if !file.emptyPages.isEmpty {
                    let pages = file.emptyPages.map(String.init).joined(separator: ", ")
                    missingPages.append("\(url.lastPathComponent) · \(pages)")
                }
            } catch is CancellationError {
                break
            } catch {
                app.showToast("\(url.lastPathComponent)：\(error.localizedDescription)", tone: .warning)
            }
        }
        if !localFallbacks.isEmpty {
            let files = localFallbacks.joined(separator: "、")
            app.showToast(String(localized: "公式识别未完成，已改用本机导入：\(files)"), tone: .warning)
        }
        if !missingPages.isEmpty {
            let details = missingPages.joined(separator: "\n")
            app.showToast(String(localized: "以下 PDF 页面未提取到文字：\(details)"), tone: .warning)
        }
        if added > 0 {
            Haptics.select()
            await load()
            // Apple's vectors are made by the engine on its own; a provider set up here runs now.
            if let provider = EmbeddingProvider.current {
                do { try await provider.indexPending(client) } catch { app.showToast(error.localizedDescription, tone: .warning) }
                status = try? await client.knowledgeStatus()
            }
        }
    }

    private func delete(_ document: KnowledgeDocument) async {
        Haptics.firm()
        do {
            try await client.deleteDocument(document.id)
            documents.removeAll { $0.id == document.id }
            if let cols = try? await client.knowledgeCollections() { collections = cols }
            status = try? await client.knowledgeStatus()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

struct KnowledgeSearchPage: View {
    @Environment(AppModel.self) private var app
    var collectionId: Int? = nil
    @State private var query = ""
    @State private var result: KnowledgeSearchResult?
    @State private var searching = false
    @State private var opened: KnowledgeHit?

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            if let result {
                Section {
                    if result.results.isEmpty {
                        Text("没有找到相关内容。").font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(result.results) { hit in
                        Button { opened = hit } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(hit.label).font(.caption).foregroundStyle(.secondary)
                                Text(hit.excerpt).font(.callout).foregroundStyle(.primary).lineLimit(4)
                            }
                        }
                    }
                } footer: {
                    Text(modeText(result.mode))
                }
            }
        }
        .groupedList()
        .navigationTitle("搜索知识库")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: Text("关键词或一句话"))
        .onSubmit(of: .search) { Task { await search() } }
        .overlay { if searching { ProgressView() } }
        .sheet(item: $opened) { hit in
            NavigationStack { KnowledgeChunkPage(hit: hit) }
        }
    }

    private func modeText(_ mode: String) -> String {
        switch mode {
        case "hybrid": String(localized: "按关键词和语义一起排序。")
        case "fts", "like": String(localized: "按关键词排序。")
        default: ""
        }
    }

    private func search() async {
        guard !trimmed.isEmpty else { return }
        searching = true
        defer { searching = false }
        let client = LearningClient(engine: app.client)
        var vectors: [(model: String, vector: [Float])] = []
        if let provider = EmbeddingProvider.current, let vector = try? await provider.embed([trimmed]).first {
            vectors.append((provider.engineModel, vector))
        }
        do {
            result = try await client.searchKnowledge(trimmed, queryVectors: vectors, collectionId: collectionId)
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

/// One hit in full: the citation and the chunk's text.
struct KnowledgeChunkPage: View {
    @Environment(\.dismiss) private var dismiss
    let hit: KnowledgeHit

    var body: some View {
        List {
            Section {
                LabeledContent("出处") { Text(hit.label) }
            }
            Section {
                Text(hit.excerpt).textSelection(.enabled)
            } header: {
                Text("原文片段")
            }
        }
        .groupedList()
        .navigationTitle(hit.documentTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
    }
}

struct KnowledgeSettingsPage: View {
    @Environment(AppModel.self) private var app
    @State private var settings: LearningSettings?
    @State private var available = false
    @State private var baseURL = EmbeddingProvider.current?.baseURL ?? ""
    @State private var model = EmbeddingProvider.current?.model ?? ""
    @State private var apiKey = ""
    @State private var hasKey = LearningKeychain.read(EmbeddingProvider.keyAccount)?.isEmpty == false
    @State private var working = false

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { settings?.appleEmbedding ?? true }, set: { on in Task { await setApple(on) } })) {
                    Text("使用 Apple 设备端句向量")
                }
                .disabled(settings == nil || !available)
            } footer: {
                if available {
                    Text("默认方案：在设备上用 Apple 的句向量按语义检索，再和关键词结果合并排序，不联网、不需要 Key。没有对应语言句向量的资料只按关键词检索。")
                } else {
                    Text("这个环境没有 Apple 的句向量，只能按关键词检索。")
                }
            }
            Section {
                TextField("https://api.example.com/v1", text: $baseURL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("模型，例如 text-embedding-3-small", text: $model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField(hasKey ? String(localized: "已保存，留空表示不修改") : String(localized: "API Key"), text: $apiKey)
                Button("保存") { save() }.disabled(working)
                if EmbeddingProvider.current != nil {
                    Button("用这个服务为全部资料建立向量") { Task { await indexAll() } }.disabled(working)
                    Button("停用这个服务", role: .destructive) { remove() }.disabled(working)
                }
            } header: {
                Text("OpenAI 兼容向量服务（可选）")
            } footer: {
                Text("填写后，导入和搜索时会把资料文字发给这个服务来生成向量。Key 只保存在这台设备的钥匙串里，不会交给引擎。")
            }
        }
        .navigationTitle("向量与检索设置")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            settings = try? await client.settings()
            available = (try? await client.knowledgeStatus())?.appleEmbedding.available ?? false
        }
    }

    private func setApple(_ on: Bool) async {
        do { settings = try await client.setAppleEmbedding(on) } catch { app.showToast(error.localizedDescription, tone: .warning) }
    }

    private func save() {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = EmbeddingProvider(baseURL: base, model: name)
        guard !name.isEmpty, provider.endpoint != nil else {
            app.showToast(String(localized: "地址必须以 https:// 开头，并且要填写模型"), tone: .warning)
            return
        }
        EmbeddingProvider.save(provider)
        if !apiKey.isEmpty { LearningKeychain.write(EmbeddingProvider.keyAccount, apiKey); apiKey = ""; hasKey = true }
        Haptics.select()
    }

    private func remove() {
        EmbeddingProvider.save(nil)
        LearningKeychain.write(EmbeddingProvider.keyAccount, nil)
        baseURL = ""; model = ""; apiKey = ""; hasKey = false
    }

    private func indexAll() async {
        guard let provider = EmbeddingProvider.current else { return }
        working = true
        defer { working = false }
        do {
            let stored = try await provider.indexPending(client)
            app.showToast(String(localized: "已为 \(stored) 段建立向量"))
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}
