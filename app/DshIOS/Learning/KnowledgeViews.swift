import PDFKit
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
    @State private var importParser: PDFImportParser = .local
    @State private var editingDocling = false
    @State private var doclingAddress = DoclingPDF.address
    @State private var doclingKey = ""
    @State private var clearDoclingKey = false
    @State private var importing = false
    @State private var pendingUpload: ExternalImport?
    @State private var deleting: KnowledgeDocument?
    @State private var creatingCollection = false
    @State private var newCollectionName = ""

    private var client: LearningClient { LearningClient(engine: app.client) }

    private struct ExternalImport {
        let files: [URL]
        let parser: PDFImportParser
        let destination: URL
        let collection: Int?
    }
    private static let types: [UTType] = [.plainText, .pdf] + [
        UTType(filenameExtension: "md"),
        UTType(filenameExtension: "markdown"),
        UTType(filenameExtension: "docx"),
    ].compactMap { $0 }

    private var importTypes: [UTType] {
        switch importParser {
        case .local: Self.types
        case .vision, .mineru: [.pdf]
        case .docling: [.pdf] + DoclingPDF.officeExtensions.compactMap { UTType(filenameExtension: $0) }
        }
    }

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
                        Button { pickFiles(.local) } label: {
                            Label("导入资料（txt / md / docx / PDF）", systemImage: "doc.badge.plus")
                        }
                        Button { pickFiles(.mineru) } label: {
                            Label("导入 PDF 并识别公式（MinerU 云端）", systemImage: "function")
                        }
                        Button { pickFiles(.vision) } label: {
                            Label("用 Apple Vision 识别整份 PDF", systemImage: "text.viewfinder")
                        }
                        Button { pickFiles(.docling) } label: {
                            Label("用 Docling 导入资料", systemImage: "doc.text.magnifyingglass")
                        }
                        Button { openDoclingSettings() } label: {
                            Label("Docling 服务设置", systemImage: "gearshape")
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
        .sheet(isPresented: $editingDocling) {
            NavigationStack { doclingSettings }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: importTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result, !urls.isEmpty {
                let collection = selectedCollectionId
                switch importParser {
                case .local, .vision:
                    let parser = importParser
                    Task { await importFiles(urls, parser: parser, docling: nil, collection: collection) }
                case .mineru:
                    pendingUpload = ExternalImport(files: urls, parser: .mineru, destination: MinerUPDF.api, collection: collection)
                case .docling:
                    guard let endpoint = DoclingPDF.endpoint(DoclingPDF.address) else {
                        openDoclingSettings()
                        return
                    }
                    pendingUpload = ExternalImport(files: urls, parser: .docling, destination: endpoint, collection: collection)
                }
            }
        }
        .alert("上传文件", isPresented: Binding(get: { pendingUpload != nil }, set: { if !$0 { pendingUpload = nil } }),
               presenting: pendingUpload) { upload in
            Button("取消", role: .cancel) { pendingUpload = nil }
            Button("上传文件") {
                pendingUpload = nil
                Task { await importFiles(upload.files, parser: upload.parser,
                                         docling: upload.parser == .docling ? upload.destination : nil,
                                         collection: upload.collection) }
            }
        } message: { upload in
            Text("将把所选的 \(upload.files.count) 份文件发送到以下服务进行解析：\n\(upload.destination.absoluteString)")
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
                            if document.hasPDF == true {
                                NavigationLink {
                                    KnowledgePDFPage(documentId: document.id, title: document.title, sourceRevision: document.sourceRevision)
                                } label: { Label(document.title, systemImage: icon(document.kind)) }
                            } else {
                                Label(document.title, systemImage: icon(document.kind))
                            }
                            if document.kind == "ocr" {
                                Text("离线 OCR")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        HStack {
                            Text("\(document.chunkCount) 段 · \(document.chars) 字")
                            if let raw = document.parser, let parser = PDFImportParser(rawValue: raw) {
                                Text(verbatim: parser.label)
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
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

    private func pickFiles(_ parser: PDFImportParser) {
        if parser == .docling, DoclingPDF.endpoint(DoclingPDF.address) == nil {
            openDoclingSettings()
            return
        }
        importParser = parser
        picking = true
    }

    private func openDoclingSettings() {
        doclingAddress = DoclingPDF.address
        doclingKey = ""
        clearDoclingKey = false
        editingDocling = true
    }

    private var doclingSettings: some View {
        Form {
            Section {
                TextField("Docling 服务地址（HTTPS）", text: $doclingAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                SecureField(DoclingPDF.hasKey ? "已保存密钥（可替换）" : "API 密钥（选填）", text: $doclingKey)
                    .disabled(clearDoclingKey)
                if DoclingPDF.hasKey { Toggle("清除已保存的密钥", isOn: $clearDoclingKey) }
            } footer: {
                Text("选择 Docling 导入时，所选文件会发送到这个服务。支持解析 PDF、Word、PPTX、XLSX、CSV 和 HTML。")
            }
        }
        .navigationTitle("Docling 服务设置")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { editingDocling = false } }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    DoclingPDF.save(address: doclingAddress, key: doclingKey, clearKey: clearDoclingKey)
                    editingDocling = false
                }
                .disabled(DoclingPDF.endpoint(doclingAddress) == nil)
            }
        }
    }

    private func importFiles(_ urls: [URL], parser: PDFImportParser, docling: URL?, collection targetCol: Int?) async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        let embeddingProvider = EmbeddingProvider.current
        var added: [Int: KnowledgeDocument] = [:]
        var missingPages: [String] = []
        var localFallbacks: [String] = []
        for url in urls {
            do {
                let sourceName = url.lastPathComponent
                let title = (sourceName as NSString).deletingPathExtension
                if KnowledgeFiles.kind(of: sourceName) == "pdf" {
                    let task = Task.detached(priority: .userInitiated) { try KnowledgePDFImport.copySource(url) }
                    let staged = try await task.value
                    defer { try? FileManager.default.removeItem(at: staged.source) }
                    let parse = Task.detached(priority: .userInitiated) {
                        try await KnowledgePDFImport.parse(staged.source, token: staged.token, parser: parser, docling: docling)
                    }
                    let pdf = try await withTaskCancellationHandler { try await parse.value } onCancel: { parse.cancel() }
                    let document = try await client.importPDF(title: title, kind: pdf.usedOCR ? "ocr" : "pdf", sections: pdf.sections,
                                                   sourceName: sourceName, collectionId: targetCol, parser: parser.rawValue, sourceToken: staged.token)
                    added[document.id] = document
                    if staged.token == nil {
                        app.showToast(String(localized: "已导入识别内容。超过 64 MB 的 PDF 不随知识库保存原件。"), tone: .warning)
                    }
                    if !pdf.missedRanges.isEmpty { localFallbacks.append("\(sourceName) · \(pdf.missedRanges.joined(separator: ", "))") }
                    if !pdf.emptyPages.isEmpty { missingPages.append("\(sourceName) · \(pdf.emptyPages.map(String.init).joined(separator: ", "))") }
                } else if parser == .docling, let docling {
                    let text = try await DoclingPDF.office(url, endpoint: docling)
                    let document = try await client.importDocument(title: title, kind: "md", text: text, sourceName: sourceName, collectionId: targetCol)
                    added[document.id] = document
                } else {
                    let task = Task.detached(priority: .userInitiated) { try KnowledgeFiles.read(url) }
                    let file = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                    let document = try await client.importDocument(title: file.title, kind: file.kind, text: file.text, sourceName: sourceName, collectionId: targetCol)
                    added[document.id] = document
                }
            } catch is CancellationError {
                break
            } catch DoclingPDF.Failure.destinationChanged {
                app.showToast(DoclingPDF.Failure.destinationChanged.localizedDescription, tone: .warning)
                break
            } catch {
                app.showToast("\(url.lastPathComponent)：\(error.localizedDescription)", tone: .warning)
            }
        }
        if !localFallbacks.isEmpty {
            let files = localFallbacks.joined(separator: "、")
            app.showToast(String(localized: "部分页面的在线解析未完成，已改用本机识别：\(files)"), tone: .warning)
        }
        if !missingPages.isEmpty {
            let details = missingPages.joined(separator: "\n")
            app.showToast(String(localized: "以下 PDF 页面未提取到文字：\(details)"), tone: .warning)
        }
        if !added.isEmpty {
            Haptics.select()
            await load()
            // Apple's vectors are made by the engine on its own; a provider set up here runs now.
            if let provider = embeddingProvider, EmbeddingProvider.current == provider, !Task.isCancelled {
                do {
                    for document in added.values.sorted(by: { $0.id < $1.id }) {
                        try await provider.indexPending(client, document: document)
                    }
                } catch is CancellationError {} catch { app.showToast(error.localizedDescription, tone: .warning) }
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
    @State private var activeSearch: UUID?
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
        .overlay { if activeSearch != nil { ProgressView() } }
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
        let submitted = trimmed
        guard !submitted.isEmpty else { return }
        let search = UUID()
        activeSearch = search
        defer { if activeSearch == search { activeSearch = nil } }
        let client = LearningClient(engine: app.client)
        var vectors: [(model: String, vector: [Float])] = []
        if let provider = EmbeddingProvider.current, let vector = try? await provider.embed([submitted]).first {
            vectors.append((provider.engineModel, vector))
        }
        do {
            guard activeSearch == search, submitted == trimmed else { return }
            let response = try await client.searchKnowledge(submitted, queryVectors: vectors, collectionId: collectionId)
            if activeSearch == search, submitted == trimmed { result = response }
        } catch {
            if activeSearch == search, submitted == trimmed {
                app.showToast(error.localizedDescription, tone: .warning)
            }
        }
    }
}

/// One hit in full: the citation and the chunk's text.
struct KnowledgeChunkPage: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    let hit: KnowledgeHit
    @State private var document: KnowledgeDocument?
    @State private var chunk: KnowledgeChunk?

    var body: some View {
        List {
            Section {
                LabeledContent("出处") { Text(hit.label) }
                if document?.hasPDF == true {
                    NavigationLink {
                        KnowledgePDFPage(documentId: hit.documentId, title: hit.documentTitle, sourceRevision: hit.sourceRevision, startPage: hit.pageStart ?? 1)
                    } label: { Label("查看 PDF 原页", systemImage: "doc.richtext") }
                }
            }
            Section {
                Text(verbatim: chunk?.text ?? hit.excerpt).textSelection(.enabled)
            } header: {
                Text("原文片段")
            }
        }
        .groupedList()
        .navigationTitle(hit.documentTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // A legacy hit can still show the saved quote, but cannot prove which
            // document the current numeric IDs refer to.
            guard let revision = hit.sourceRevision else { return }
            let client = LearningClient(engine: app.client)
            async let source: KnowledgeDocument? = try? client.call("kb.documents.get", [
                "id": .number(Double(hit.documentId)), "sourceRevision": .string(revision),
            ], as: KnowledgeDocument.self)
            async let detail: KnowledgeChunk? = try? client.call("kb.chunks.get", [
                "id": .number(Double(hit.chunkId)), "documentId": .number(Double(hit.documentId)), "sourceRevision": .string(revision),
            ], as: KnowledgeChunk.self)
            (document, chunk) = await (source, detail)
        }
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
    }
}

private struct KnowledgeChunk: Decodable { let text: String }

private struct KnowledgePDFPage: View {
    @Environment(AppModel.self) private var app
    let documentId: Int
    let title: String
    let sourceRevision: String?
    var startPage = 1
    @State private var pdf: PDFDocument?
    @State private var error: String?

    var body: some View {
        Group {
            if let pdf {
                KnowledgePDFReader(document: pdf, startPage: startPage)
            } else if let error {
                Text(verbatim: error).padding()
            } else {
                ProgressView()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: documentId) {
            do {
                let data = try await LearningClient(engine: app.client).documentPDF(documentId, sourceRevision: sourceRevision)
                guard let document = PDFDocument(data: data) else { throw KnowledgeImportError.unreadablePDF }
                pdf = document
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct KnowledgePDFReader: UIViewRepresentable {
    let document: PDFDocument
    let startPage: Int

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = document
        if let page = document.page(at: max(0, startPage - 1)) { view.go(to: page) }
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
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
        hasKey = EmbeddingProvider.save(provider, key: apiKey)
        apiKey = ""
        Haptics.select()
    }

    private func remove() {
        EmbeddingProvider.save(nil)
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
