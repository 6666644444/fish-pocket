import ImageIO
import PDFKit
import QuickLook
import SwiftUI
import WebKit

/// What the files page and its search follow. The web keeps these per workspace root in
/// browser storage (`dsh.sidebar-files.workspace-search.v1`), not in the engine; here they
/// are the app's own, one choice for every workspace.
private enum FileSearchPreference {
    static let showHidden = "dsh.files.showHidden"
    static let respectIgnore = "dsh.files.respectIgnore"
    /// The web's default exclusion list (`search-rules.ts`). Its settings panel edits the list;
    /// here it is fixed. A name without `/` is left out at any depth, with what it holds.
    static let excluded = [
        ".git", ".hg", ".next", ".pnpm-store", ".svn", ".turbo", ".yarn", "build", "coverage", "dist", "node_modules",
        ".DS_Store", ".Spotlight-V100", ".Trashes", ".fseventsd", "Thumbs.db", "desktop.ini", "$RECYCLE.BIN", "System Volume Information",
    ]
}

/// One directory of the session workspace (the workbench 文件 tab): folders
/// push, files open their preview; files this session changed are marked. The
/// listing follows `workspaceFiles/changes` while on screen (S-75). As on the
/// web's files page, names starting with a dot stay out until 显示隐藏项 is on,
/// and the magnifier searches the whole workspace.
struct DirectoryView: View {
    @Environment(AppModel.self) private var app
    let sessionId: String
    let path: String
    let title: String
    let root: String?
    var modified: Set<String> = []
    @State private var entries: [(name: String, type: String, size: Int?)] = []
    @State private var truncated = false
    @State private var error: String?
    @State private var loading = true
    @State private var pendingReload: Task<Void, Never>?
    @AppStorage(FileSearchPreference.showHidden) private var showHidden = false
    #if DEBUG
    /// `-dshOpen filesearch`: the workspace root opens on its search page, for screenshots.
    @State private var searchShown = UserDefaults.standard.string(forKey: "dshOpen") == "filesearch"
    #endif

    private var shown: [(name: String, type: String, size: Int?)] {
        showHidden ? entries : entries.filter { !$0.name.hasPrefix(".") }
    }

    var body: some View {
        List {
            Section {
                if let error { Text(error).foregroundStyle(Palette.removed) }
                ForEach(shown, id: \.name) { entry in
                    let child = path == "." ? entry.name : "\(path)/\(entry.name)"
                    if entry.type == "other" {
                        // Neither a file nor a directory: nothing to open.
                        row(entry, child)
                            .opacity(0.45)
                            .accessibilityHint("这不是文件或目录，没法打开。")
                    } else {
                        NavigationLink {
                            if entry.type == "directory" {
                                DirectoryView(sessionId: sessionId, path: child, title: entry.name, root: root, modified: modified)
                            } else {
                                FileContentView(sessionId: sessionId, path: child, root: root)
                            }
                        } label: {
                            row(entry, child)
                        }
                        .contextMenu {
                            Button { copyToPasteboard(absolute(child)) } label: { Label("复制路径", systemImage: "doc.on.doc") }
                            Button { copyToPasteboard(child) } label: { Label("复制相对路径", systemImage: "doc.on.clipboard") }
                        }
                    }
                }
                if truncated { Text("条目太多，只显示了一部分。").font(.footnote).foregroundStyle(Palette.secondary) }
            } header: {
                HStack(spacing: 0) {
                    Text(displayPath).font(.footnote).foregroundStyle(Palette.secondary)
                        .lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 8)
                    Button { showHidden.toggle(); Haptics.select() } label: { tool(showHidden ? "eye" : "eye.slash") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("显示隐藏项")
                        .accessibilityAddTraits(showHidden ? .isSelected : [])
                    NavigationLink {
                        WorkspaceSearchView(sessionId: sessionId, root: root, modified: modified)
                    } label: {
                        tool("magnifyingglass")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("搜索文件")
                }
                .textCase(nil)
            }
            .groupedRow()
        }
        .groupedList()
        .overlay {
            if loading {
                ProgressView()
            } else if entries.isEmpty && error == nil {
                ContentUnavailableView("空文件夹", systemImage: "folder")
            } else if shown.isEmpty && error == nil {
                // Every entry here is a hidden one.
                ContentUnavailableView("隐藏项未显示", systemImage: "eye.slash")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        #if DEBUG
        .navigationDestination(isPresented: path == "." ? $searchShown : .constant(false)) {
            WorkspaceSearchView(sessionId: sessionId, root: root, modified: modified)
        }
        #endif
        .refreshable { await load() }
        // Lists, then follows; a reconnect drops the stream and may have missed changes.
        .task(id: app.generation) { await watch() }
        .onDisappear { pendingReload?.cancel() }
    }

    /// A control beside the path. The workbench hides the navigation bar on its root, so these
    /// sit in the list, not in a toolbar.
    private func tool(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.subheadline).foregroundStyle(Palette.ink)
            .frame(width: 44, height: 36).contentShape(Rectangle())
    }

    private func row(_ entry: (name: String, type: String, size: Int?), _ child: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.type == "directory" ? "folder" : "doc").foregroundStyle(Palette.secondary).frame(width: 20)
            Text(entry.name).font(.callout).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Group {
                if modified.contains(child) || (entry.type == "directory" && modified.contains { $0.hasPrefix(child + "/") }) {
                    Text("已修改")
                } else if let size = entry.size, entry.type != "directory" {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                }
            }
            .font(.footnote)
            .foregroundStyle(Palette.secondary)
        }
        .frame(minHeight: 34)
    }

    /// `~/…`, as the design shows workspace paths.
    private var displayPath: String {
        let base = root.map { path == "." ? $0 : "\($0)/\(path)" } ?? path
        return base.hasPrefix(EnginePaths.home) ? "~" + base.dropFirst(EnginePaths.home.count) : base
    }

    private func absolute(_ child: String) -> String { root.map { "\($0)/\(child)" } ?? child }

    private func load() async {
        do {
            let value = try await app.client.call("workspaceFiles/list", ["workspaceFileScopeId": .string(sessionId), "path": .string(path)])
            entries = value["entries"].array.map { ($0["name"].string ?? "", $0["type"].string ?? "other", $0["size"].int) }
                .sorted { lhs, rhs in
                    if (lhs.type == "directory") != (rhs.type == "directory") { return lhs.type == "directory" }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            truncated = value["truncated"].bool ?? false
            error = nil
        } catch is CancellationError {
        } catch let failure as URLError where failure.code == .cancelled {
        } catch {
            self.error = Self.message(error)
        }
        loading = false
    }

    private static func message(_ error: Error) -> String {
        switch (error as? EngineError)?.code {
        case "workspace-file/not-found": return String(localized: "这个目录不在了。可能已被移动或删除。")
        case "workspace-file/outside-workspace": return String(localized: "这个目录在工作区之外，无法读取。")
        case "workspace-file/not-directory": return String(localized: "这不是一个目录。")
        default: return String(localized: "读取失败：\(error.localizedDescription)")
        }
    }

    /// Re-list on each change after `ready`, coalescing a burst. A backend that
    /// cannot watch fails this stream, and the page stays on manual refresh.
    private func watch() async {
        await load()
        do {
            for try await frame in app.mux.open("workspaceFiles/changes", ["workspaceFileScopeId": .string(sessionId), "path": .string(path)]) {
                guard frame["kind"].string == "change" else { continue }
                pendingReload?.cancel()
                pendingReload = Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    if !Task.isCancelled { await load() }
                }
            }
        } catch {}
    }
}

/// The whole workspace searched by name or path (`workspaceFiles/search`, the web's files
/// search): the engine walks every folder, listed here or not. A page of its own under the
/// system's search field, since the files root has no navigation bar to hold one. A word
/// without `/` matches names, one with `/` matches paths from the workspace root; the
/// matches are a flat list in the engine's order, shallow first.
private struct WorkspaceSearchView: View {
    @Environment(AppModel.self) private var app
    let sessionId: String
    let root: String?
    let modified: Set<String>
    #if DEBUG
    /// `-dshQuery <text>` opens the page on a search, for screenshots.
    @State private var query = UserDefaults.standard.string(forKey: "dshQuery") ?? ""
    #else
    @State private var query = ""
    #endif
    /// The field takes the keyboard as the page opens.
    @State private var active = true
    /// The last search that came back; it stays up while the next one is out.
    @State private var found: Found?
    @State private var failure: String?
    @State private var pending = false
    /// Bumped by 重试.
    @State private var attempt = 0
    @AppStorage(FileSearchPreference.showHidden) private var showHidden = false
    @AppStorage(FileSearchPreference.respectIgnore) private var respectIgnore = true

    private struct Match: Identifiable {
        /// From the workspace root, `/`-joined.
        let path: String
        let directory: Bool
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
        /// The folder it is in, empty at the root.
        var folder: String { (path as NSString).deletingLastPathComponent }
    }

    private struct Found {
        /// What was searched for, marked in the names.
        var query: String
        var matches: [Match]
        /// More matched than the engine returns.
        var truncated: Bool
        /// The engine stopped at its file limit, or could not read some folder.
        var incomplete: Bool
    }

    /// Everything a search depends on: a change in any of it searches again.
    private struct Request: Hashable {
        var query: String
        var includeHidden: Bool
        var respectIgnore: Bool
        var attempt: Int
        /// A new connection: the search a dropped one took down runs again.
        var generation: Int
    }

    var body: some View {
        // Whitespace around the text does not change what matches.
        let request = Request(query: query.trimmed, includeHidden: showHidden, respectIgnore: respectIgnore, attempt: attempt, generation: app.generation)
        List {
            if !request.query.isEmpty {
                Section {
                    if let failure {
                        Text(failure).foregroundStyle(Palette.removed)
                        Button("重试") { attempt += 1 }
                    }
                    if let found {
                        ForEach(found.matches) { match in link(match, marking: found.query) }
                    }
                } header: {
                    status
                } footer: {
                    notes
                }
                .groupedRow()
            }
        }
        .groupedList()
        .scrollDismissesKeyboard(.immediately)
        .overlay(alignment: .top) {
            if request.query.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(Palette.ink)
                    Text("按名称搜索整个工作区，带 / 时匹配路径").font(.subheadline).foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 32)
                .padding(.top, 72)
                .accessibilityElement(children: .combine)
                .allowsHitTesting(false)
            }
        }
        .navigationTitle("搜索文件")
        .navigationBarTitleDisplayMode(.inline)
        .fileSearchField(text: $query, isPresented: $active)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        // The field's own 取消 (✕ from iOS 26) is the way out, as on the session search page:
        // before iOS 26 an active search hides the bar, and the back button with it. Never while
        // there is text, so that only ending the search leaves the page.
        .dismisses(when: !active && query.isEmpty)
        .task(id: request) { await search(request) }
    }

    /// How many matched, a spinner while a search is out, and what the search leaves out.
    /// In the list rather than the bar: before iOS 26 an active search field takes the bar's buttons away.
    private var status: some View {
        HStack(spacing: 8) {
            if let found {
                if found.matches.isEmpty { Text("没有匹配项") } else { Text("\(found.matches.count) 个结果") }
            }
            if pending { ProgressView().controlSize(.small) }
            Spacer(minLength: 8)
            Menu {
                Toggle("显示隐藏项", isOn: $showHidden)
                Toggle("跳过 .gitignore 忽略的文件", isOn: $respectIgnore)
            } label: {
                Image(systemName: "slider.horizontal.3").font(.subheadline).foregroundStyle(Palette.ink)
                    .frame(width: 44, height: 36).contentShape(Rectangle())
            }
            .accessibilityLabel("搜索设置")
        }
        .font(.footnote)
        .textCase(nil)
    }

    /// Under the matches: what may have kept a match out of an empty result, and what a cut
    /// or partial result is missing.
    @ViewBuilder
    private var notes: some View {
        if let found {
            VStack(alignment: .leading, spacing: 4) {
                if found.matches.isEmpty {
                    if !showHidden { Text("没搜隐藏项。") }
                    if respectIgnore { Text("没搜 .gitignore 忽略的文件。") }
                    Text("没搜 node_modules、dist、build 这类目录。")
                }
                if found.truncated { Text("只显示前 \(found.matches.count) 个结果，请缩小搜索范围。") }
                if found.incomplete { Text("文件太多，或有目录没读到，结果可能不全。") }
            }
        }
    }

    private func link(_ match: Match, marking needle: String) -> some View {
        NavigationLink {
            if match.directory {
                DirectoryView(sessionId: sessionId, path: match.path, title: match.name, root: root, modified: modified)
            } else {
                FileContentView(sessionId: sessionId, path: match.path, root: root)
            }
        } label: {
            row(match, marking: needle)
        }
        .contextMenu {
            Button { copyToPasteboard(root.map { "\($0)/\(match.path)" } ?? match.path) } label: { Label("复制路径", systemImage: "doc.on.doc") }
            Button { copyToPasteboard(match.path) } label: { Label("复制相对路径", systemImage: "doc.on.clipboard") }
        }
    }

    /// The name, and under it the folder: the same name can match in many places.
    private func row(_ match: Match, marking needle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: match.directory ? "folder" : "doc").foregroundStyle(Palette.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.marked(match.name, needle)).font(.callout).lineLimit(1).truncationMode(.middle)
                if !match.folder.isEmpty {
                    Text(match.folder).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 8)
            if modified.contains(match.path) || (match.directory && modified.contains { $0.hasPrefix(match.path + "/") }) {
                Text("已修改").font(.footnote).foregroundStyle(Palette.secondary)
            }
        }
        .frame(minHeight: 34)
    }

    /// The name with every occurrence of the query in semibold, case ignored, as the web's
    /// result tree marks them. A query with `/` matched the path, so no name holds it.
    private static func marked(_ name: String, _ needle: String) -> AttributedString {
        var text = AttributedString(name)
        var start = text.startIndex
        while start < text.endIndex, let range = text[start...].range(of: needle, options: .caseInsensitive) {
            text[range].swiftUI.font = Font.callout.weight(.semibold)
            start = range.upperBound
        }
        return text
    }

    /// A newer request cancels this one, the wait included, so only the last answer is drawn.
    private func search(_ request: Request) async {
        guard !request.query.isEmpty else {
            found = nil
            failure = nil
            pending = false
            return
        }
        // A new search takes a shown failure away; matches stay until the answer replaces them.
        failure = nil
        do {
            // Typing settles first, and the spinner waits with it: no blink per keystroke.
            try await Task.sleep(for: .milliseconds(250))
            pending = true
            let value = try await app.client.call("workspaceFiles/search", [
                "workspaceFileScopeId": .string(sessionId),
                "request": [
                    "query": .string(request.query),
                    "excludedPaths": .array(FileSearchPreference.excluded.map { JSON.string($0) }),
                    "includeHidden": .bool(request.includeHidden),
                    "respectGitignore": .bool(request.respectIgnore),
                ],
            ])
            try Task.checkCancellation()
            found = Found(
                query: request.query,
                matches: value["matches"].array.map { Match(path: $0["path"].string ?? "", directory: $0["type"].string == "directory") },
                truncated: value["truncated"].bool ?? false,
                incomplete: value["incomplete"].bool ?? false
            )
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            if !(error is EngineError) {
                // Not the engine's answer but the connection's. That comes back by itself, and the
                // new `generation` searches again; only one that stays down is reported.
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { return }
            }
            found = nil
            failure = Self.message(error)
        }
        pending = false
    }

    private static func message(_ error: Error) -> String {
        let reason: String
        switch (error as? EngineError)?.code {
        case "workspace-file/not-found": reason = String(localized: "这个目录不在了。可能已被移动或删除。")
        case "workspace-file/not-directory": reason = String(localized: "这不是一个目录。")
        default: reason = error.localizedDescription
        }
        return String(localized: "搜索失败：\(reason)")
    }
}

private extension View {
    /// The system's search field for the files search. From iOS 26 it sits at the bottom, by the
    /// keyboard, as on the session search page. Before, in the bar's drawer and always in view,
    /// so the page is pushed with its field already there.
    @ViewBuilder
    func fileSearchField(text: Binding<String>, isPresented: Binding<Bool>) -> some View {
        if #available(iOS 26.0, *) {
            searchable(text: text, isPresented: isPresented, prompt: "搜索文件")
                .toolbar { DefaultToolbarItem(kind: .search, placement: .bottomBar) }
        } else {
            searchable(text: text, isPresented: isPresented, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索文件")
        }
    }
}

/// A file link opened from a reply (C-23): the preview in its own sheet. A remote session's
/// file is read from its computer.
struct FilePreviewSheet: View {
    let scope: FileLinkScope
    let path: String
    var lines: ClosedRange<Int>? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let deviceId = scope.deviceId {
                    RemoteFileView(file: .device(deviceId: deviceId, root: scope.root, path: path), lines: lines)
                } else {
                    FileContentView(sessionId: scope.sessionId, path: path, root: scope.root, lines: lines)
                }
            }
            .closeButton(dismiss)
        }
    }
}

/// One file (S-78): the renderer its name selects, 打开方式 where there are
/// alternatives, and a banner when the file changes under the open preview.
/// Workspace files live in the app's own container, so image and PDF bytes come
/// straight from disk; text goes through `workspaceFiles/read`, page by page.
/// `lines` (from a `#L24-L30` link) is highlighted and scrolled to.
struct FileContentView: View {
    @Environment(AppModel.self) private var app
    let sessionId: String
    let path: String
    let root: String?
    var lines: ClosedRange<Int>? = nil

    var body: some View {
        // A different file or session must not inherit a previous preview's
        // decoded bytes, Quick Look URL, completion state or watch stream.
        let target = FilePreviewTarget(client: ObjectIdentifier(app.client), sessionId: sessionId, path: path, root: root)
        LocalFilePreview(target: target, lines: lines).id(target)
    }
}

private struct FilePreviewTarget: Hashable {
    let client: ObjectIdentifier
    let sessionId: String
    let path: String
    let root: String?
}

private struct LocalFilePreview: View {
    @Environment(AppModel.self) private var app
    let target: FilePreviewTarget
    let lines: ClosedRange<Int>?
    private var sessionId: String { target.sessionId }
    private var path: String { target.path }
    private var root: String? { target.root }

    @State private var chosen: FileRenderer?
    @State private var firstLine = 1
    @State private var text: [String] = []
    @State private var eof = true
    @State private var loaded = false
    @State private var loadingMore = false
    @State private var failure: FileFailure?
    /// The tail page failed; what is on screen stays.
    @State private var moreFailed: String?
    @State private var absolutePath: String?
    @State private var version: String?
    @State private var observation = FilePreviewObservation()
    private var observed: String? { observation.version }
    private var absent: Bool { observation.absent }
    @State private var resolvedStatRevision: Int?
    @State private var wrap = true
    @State private var preview: URL?
    @State private var pageExport: URL?
    /// Bumped by 重新读取: renderers that hold decoded bytes start over.
    @State private var revision = 0
    private let limit = 5000

    private var name: String { URL(fileURLWithPath: path).lastPathComponent }
    private var renderers: [FileRenderer] { FileRenderer.candidates(for: name) }
    /// A `#L` link needs line anchors, which rendered Markdown does not have.
    private var renderer: FileRenderer { chosen ?? (lines != nil && renderers.contains(.text) ? .text : renderers[0]) }

    private var loadKey: FilePreviewLoad {
        FilePreviewLoad(renderer: renderer, revision: revision, generation: app.generation)
    }

    var body: some View {
        let key = loadKey, generation = app.generation
        Group {
            if let failure, !(renderer.pagesText && loaded) {
                if failure.notText { unsupported } else { failed(failure) }
            } else if !loaded && renderer != .unsupported {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("文档渲染中...").font(.footnote).foregroundStyle(Palette.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch renderer {
                case .text: plainText
                case .markdown: markdown
                case .image: if let localURL { ZoomableImage(url: localURL).id(revision) }
                case .webImage: if let localURL { InlineImageWebView(url: localURL).id(revision) }
                case .pdf: if let localURL { PDFPreview(url: localURL).id(revision) }
                case .unsupported:
                    // Office documents, spreadsheets, audio, video: shown in place by the system's
                    // own viewer when it knows the format.
                    if OfficeDocument.supports(name) {
                        if !loaded || resolvedStatRevision != revision {
                            ProgressView("文档渲染中...")
                        } else if let localURL {
                            OfficePreviewView(url: localURL, name: name).id(revision)
                        } else { unsupported }
                    } else if let localURL, QLPreviewController.canPreview(localURL as NSURL) {
                        QuickLookView(url: localURL).id(revision).ignoresSafeArea(edges: .bottom)
                        #if DEBUG && targetEnvironment(simulator)
                        .onAppear { if loaded { OfficePreviewCheck.recordMounted(localURL) } }
                        .onChange(of: loaded) { _, ready in
                            if ready { OfficePreviewCheck.recordMounted(localURL) }
                        }
                        #endif
                    } else {
                        unsupported
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.background)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) { banner }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { actions }
        }
        .quickLookPreview($preview)
        .sheet(isPresented: Binding(get: { pageExport != nil }, set: { if !$0 { pageExport = nil } })) {
            if let pageExport { PDFPageExportView(url: pageExport) }
        }
        .task(id: key) { await load(key) }
        // The view itself is keyed by target. Reloading must not interrupt its watch.
        .task(id: generation) { await watch(generation: generation) }
    }

    /// Older content stays readable under a notice with one way to catch up.
    @ViewBuilder
    private var banner: some View {
        if absent || (observed != nil && version != nil && observed != version) {
            HStack(spacing: 12) {
                Text(absent ? "文件不存在，可能已被移动或删除" : "文件已更新，当前显示为旧内容")
                    .font(.footnote).foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
                if !absent {
                    Button("重新载入") { reload() }.buttonStyle(.capsule(.secondary, height: 44, fill: false))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            .background(Palette.grouped)
        }
    }

    private var actions: some View {
        Menu {
            if renderers.count > 1 {
                Picker("打开方式", selection: Binding(get: { renderer }, set: { chosen = $0; Haptics.select() })) {
                    ForEach(renderers, id: \.self) { Text($0.label).tag($0) }
                }
            }
            if renderer == .text {
                Toggle("自动换行", isOn: $wrap)
            }
            Button { reload() } label: { Label("重新读取文件", systemImage: "arrow.clockwise") }
            if let localURL {
                if renderer == .pdf, !absent, observed == nil || observed == version {
                    Button { pageExport = localURL } label: { Label("导出 PDF 页面", systemImage: "doc.on.doc") }
                }
                Button { copyToPasteboard(localURL.path) } label: { Label("复制路径", systemImage: "doc.on.doc") }
                Button { preview = localURL } label: { Label("快速查看", systemImage: "eye") }
                Button { presentShareSheet([localURL]) } label: { Label("分享", systemImage: "square.and.arrow.up") }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("文件操作")
    }

    private func failed(_ failure: FileFailure) -> some View {
        ContentUnavailableView {
            Label("无法打开文件", systemImage: "doc.questionmark")
        } description: {
            Text(failure.message)
        } actions: {
            if failure.retry { Button("重试") { reload() } }
            if failure.external, let localURL { Button("用快速查看打开") { preview = localURL } }
        }
    }

    /// A format with no renderer here, known or not: the file itself, and the ways to take it elsewhere.
    private var unsupported: some View {
        VStack(spacing: 20) {
            FileGlyph(name: name, height: 96)
            VStack(spacing: 6) {
                Text(name).font(.headline).foregroundStyle(Palette.ink).multilineTextAlignment(.center).lineLimit(3)
                Text(FileFormat.caption(name, bytes: localURL.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }))
                    .font(.subheadline).foregroundStyle(Palette.secondary)
            }
            if let localURL {
                HStack(spacing: 12) {
                    Button("用快速查看打开") { preview = localURL }.buttonStyle(.capsule(.secondary, height: 44, fill: false))
                    Button { presentShareSheet([localURL]) } label: { Image(systemName: "square.and.arrow.up") }
                        .buttonStyle(.capsule(.secondary, height: 44, fill: false))
                        .accessibilityLabel("分享")
                }
                .padding(.top, 4)
            }
        }
        .padding(32)
    }

    // MARK: Text

    private var plainText: some View {
        ScrollViewReader { proxy in
            ScrollView(wrap ? .vertical : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if firstLine > 1 { note("从第 \(firstLine) 行开始显示") }
                    let digits = String(firstLine + text.count).count
                    ForEach(text.indices, id: \.self) { index in
                        row(firstLine + index, text[index], digits: digits)
                    }
                    moreRow.padding(.horizontal)
                }
                .padding(.vertical)
            }
            // Short files start at the top left instead of being centred.
            .defaultScrollAnchor(.topLeading)
            .refreshable { reload() }
            .onAppear { if let lines { proxy.scrollTo(lines.lowerBound, anchor: .center) } }
        }
    }

    private func row(_ number: Int, _ line: String, digits: Int) -> some View {
        let marked = lines?.contains(number) ?? false
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(String(number))
                .foregroundStyle(marked ? AnyShapeStyle(Palette.ink) : AnyShapeStyle(.tertiary))
                .fixedSize()
                .frame(minWidth: CGFloat(digits) * 9, alignment: .trailing)
            // Without wrapping, long lines scroll sideways.
            Group {
                if wrap {
                    Text(line.isEmpty ? " " : line).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(line.isEmpty ? " " : line).fixedSize()
                }
            }
            .textSelection(.enabled)
        }
        .font(.system(.footnote, design: .monospaced))
        .padding(.horizontal)
        .padding(.vertical, 1)
        .background(marked ? Palette.ink.opacity(0.12) : .clear)
        .id(number)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).padding(.horizontal).padding(.vertical, 6)
    }

    /// The tail of a paged file: reaching it reads the next page.
    @ViewBuilder
    private var moreRow: some View {
        if let moreFailed {
            HStack {
                Text(moreFailed).font(.footnote).foregroundStyle(Palette.removed)
                Spacer()
                Button("重试") { Task { await loadMore() } }.font(.footnote)
            }
            .padding(.vertical, 8)
        } else if !eof {
            Button { Task { await loadMore() } } label: {
                HStack(spacing: 6) {
                    if loadingMore { ProgressView().controlSize(.small) }
                    Text("加载更多")
                }
                .font(.footnote)
                .frame(maxWidth: .infinity, minHeight: 36)
            }
            .disabled(loadingMore)
            .onAppear { Task { await loadMore() } }
        }
    }

    // MARK: Markdown

    private var markdown: some View {
        let document = MarkdownDocument(text.joined(separator: "\n"))
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !document.fields.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(document.fields, id: \.key) { field in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(field.key).foregroundStyle(Palette.secondary)
                                Text(field.value).textSelection(.enabled)
                            }
                        }
                    }
                    .font(.footnote)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if let raw = document.rawFrontmatter {
                    Text(raw).font(.footnote.monospaced()).foregroundStyle(Palette.secondary)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                MarkdownView(text: document.body)
                moreRow
            }
            .padding(20)
        }
        .refreshable { reload() }
    }

    // MARK: Loading

    private func reload() {
        revision += 1
    }

    private func load(_ key: FilePreviewLoad) async {
        guard !Task.isCancelled, key == loadKey, key.needsRead(resolvedStatRevision: resolvedStatRevision) else { return }
        resolvedStatRevision = nil
        failure = nil
        moreFailed = nil
        if key.renderer.pagesText { await loadText() } else { await stat(key) }
    }

    /// Fresh metadata; the renderers read the bytes from disk themselves.
    private func stat(_ key: FilePreviewLoad) async {
        let client = app.client, start = observation.revision
        func isCurrent() -> Bool {
            !Task.isCancelled && ObjectIdentifier(app.client) == target.client && key == loadKey
        }
        do {
            let value = try await FilePreviewStat.read(sessionId: sessionId, path: path,
                retryConnectionLoss: key.renderer == .unsupported, isCurrent: isCurrent, call: client.call)
            guard isCurrent() else { return }
            absolutePath = value["absolutePath"].string
            version = value["version"].string
            observation.accept(version, startedAt: start)
            loaded = true
            if key.renderer == .unsupported {
                resolvedStatRevision = key.revision
            } else if localURL == nil {
                failure = FileFailure(message: String(localized: "文件不存在，可能已被移动或删除"), retry: true, external: false)
            }
        } catch {
            guard isCurrent() else { return }
            // Only a lost transport can still benefit from the next connection.
            // Keep explicit engine failures visible until the user reloads.
            if key.renderer == .unsupported, (error as? URLError)?.code != .networkConnectionLost {
                resolvedStatRevision = key.revision
            }
            consume(error)
        }
    }

    private func loadText() async {
        // Pages hold at most `limit` lines; start early enough to show the
        // linked lines with some context before them.
        let offset = lines.map { $0.lowerBound > limit - 500 ? $0.lowerBound - 500 : 1 } ?? 1
        let start = observation.revision
        do {
            let value = try await read(offset)
            guard !Task.isCancelled else { return }
            firstLine = offset
            text = Self.split(value)
            eof = value["eof"].bool ?? true
            absolutePath = value["absolutePath"].string
            version = value["version"].string
            observation.accept(version, startedAt: start)
            loaded = true
        } catch {
            guard !Task.isCancelled else { return }
            consume(error)
        }
    }

    private func read(_ offset: Int) async throws -> JSON {
        try await app.client.call("workspaceFiles/read", ["workspaceFileScopeId": .string(sessionId), "path": .string(path), "range": ["offset": .number(Double(offset)), "limit": .number(Double(limit))]])
    }

    private static func split(_ page: JSON) -> [String] {
        (page["lines"].int ?? 0) == 0 ? [] : (page["text"].string ?? "").components(separatedBy: "\n")
    }

    private func loadMore() async {
        guard !eof, !loadingMore else { return }
        loadingMore = true
        moreFailed = nil
        defer { loadingMore = false }
        do {
            let value = try await read(firstLine + text.count)
            // The file changed between pages: its lines no longer line up, start over.
            if value["version"].string != version {
                revision += 1
                return
            }
            text += Self.split(value)
            eof = value["eof"].bool ?? true
        } catch {
            if !Self.isCancellation(error) { moreFailed = FileFailure(error).message }
        }
    }

    private func consume(_ error: Error) {
        guard !Self.isCancellation(error) else { return }
        let failure = FileFailure(error)
        if renderer.pagesText, loaded {
            // A re-read failed: what is on screen stays.
            app.showToast(failure.message)
        } else if renderer.pagesText, (error as? EngineError)?.code == "workspace-file/not-text" {
            chosen = .unsupported
        } else {
            self.failure = failure
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// `workspaceFiles/changes` for this file; a backend that cannot watch just never reports.
    private func watch(generation: Int) async {
        guard !Task.isCancelled, generation == app.generation else { return }
        do {
            for try await frame in app.mux.open("workspaceFiles/changes", ["workspaceFileScopeId": .string(sessionId), "path": .string(path)]) {
                guard !Task.isCancelled, generation == app.generation else { return }
                guard frame["kind"].string == "change" else { continue }
                observation.change(frame["change"])
            }
        } catch {}
    }

    /// Workspace files are on this device; Quick Look and sharing read them directly.
    private var localURL: URL? {
        let url: URL
        if let absolutePath { url = EnginePaths.real(absolutePath) }
        else if path.hasPrefix("/") { url = EnginePaths.real(path) }
        else if let root { url = EnginePaths.real(root).appendingPathComponent(path) }
        else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

/// A new connection can recover an unresolved Quick Look read. It must not
/// replace an open document's baseline or restart text/image renderers.
struct FilePreviewLoad: Hashable {
    let renderer: FileRenderer
    let revision: Int
    private let generation: Int?

    init(renderer: FileRenderer, revision: Int, generation: Int) {
        self.renderer = renderer
        self.revision = revision
        self.generation = renderer == .unsupported ? generation : nil
    }

    func needsRead(resolvedStatRevision: Int?) -> Bool {
        renderer != .unsupported || resolvedStatRevision != revision
    }
}

/// A watch event arriving during either attempt wins over the metadata reply,
/// even when a delete and restore happen to leave exactly the old version.
struct FilePreviewObservation {
    private(set) var revision: UInt = 0
    private(set) var absent = false
    private(set) var version: String?

    mutating func change(_ change: JSON) {
        revision &+= 1
        absent = change["absent"].bool ?? false
        if let version = change["version"].string { self.version = version }
    }

    mutating func accept(_ version: String?, startedAt start: UInt) {
        guard revision == start else { return }
        self.version = version
        absent = false
    }
}

/// Only the read-only metadata lookup may be repeated. Other RPCs use POST too.
@MainActor
enum FilePreviewStat {
    static func read(sessionId: String, path: String, retryConnectionLoss: Bool,
                     isCurrent: () -> Bool, call: (String, JSON) async throws -> JSON) async throws -> JSON {
        let args: JSON = ["workspaceFileScopeId": .string(sessionId), "path": .string(path)]
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
        }
        func request() async throws -> JSON {
            try checkCurrent()
            let value: JSON
            do {
                value = try await call("workspaceFiles/stat", args)
            } catch {
                try checkCurrent()
                throw error
            }
            try checkCurrent()
            return value
        }
        do {
            return try await request()
        } catch let error as URLError where retryConnectionLoss && error.code == .networkConnectionLost {
            return try await request()
        }
    }
}

/// How a file can be shown, picked by name as the web's preview registry does.
enum FileRenderer: Hashable {
    case text, markdown, image, webImage, pdf, unsupported

    var pagesText: Bool { self == .text || self == .markdown }

    var label: LocalizedStringKey {
        switch self {
        case .text: "纯文本"
        case .markdown: "Markdown"
        case .image, .webImage: "图片"
        case .pdf: "PDF"
        case .unsupported: "快速查看"
        }
    }

    private static let images: Set<String> = ["png", "jpg", "jpeg", "webp", "bmp", "ico", "heic", "heif", "tiff", "tif", "avif"]

    /// A picture the app decodes itself (not SVG, which takes a web view).
    static func isPicture(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "gif" || images.contains(ext)
    }

    /// Known binary formats: reading them as text only ends in a failure.
    private static let binary: Set<String> = [
        "mp4", "mov", "avi", "mkv", "webm", "flv", "wmv", "m4v", "mp3", "wav", "flac", "ogg", "m4a", "aac", "wma", "opus",
        "zip", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "tar", "jar",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "pages", "numbers",
        "exe", "dll", "so", "dylib", "bin", "o", "class", "pyc", "wasm", "ttf", "otf", "woff", "woff2", "eot",
        "dmg", "iso", "img", "sqlite", "db", "psd", "ai", "sketch",
    ]

    /// Renderers in 打开方式 order; the first is the default.
    static func candidates(for name: String) -> [FileRenderer] {
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "md" || ext == "markdown" { return [.markdown, .text] }
        if ext == "svg" { return [.webImage, .text] }
        if ext == "gif" { return [.webImage] }
        if images.contains(ext) { return [.image] }
        if ext == "pdf" { return [.pdf] }
        if binary.contains(ext) { return [.unsupported] }
        return [.text]
    }
}

/// A failed read in the preview's words, with the ways out it allows.
struct FileFailure: Equatable {
    var message: String
    /// Worth reading again.
    var retry = true
    /// Quick Look may still open what the text reader refused.
    var external = false
    /// Not text at all: shown as the file it is, not as a failed read.
    var notText = false

    init(message: String, retry: Bool, external: Bool) {
        self.message = message
        self.retry = retry
        self.external = external
    }

    init(_ error: Error) {
        let failure = error as? EngineError
        switch failure?.code {
        case "workspace-file/not-found":
            self.init(message: String(localized: "文件不存在，可能已被移动或删除"), retry: false, external: false)
        case "workspace-file/not-regular-file":
            self.init(message: String(localized: "该路径不是普通文件，没有可显示的内容"), retry: false, external: false)
        case "workspace-file/not-text":
            self.init(message: String(localized: "该格式文件暂时无法预览"), retry: false, external: true)
            notText = true
        case "workspace-file/too-large":
            let limit = failure?.detail["details"]["limit"].int ?? 0
            let size = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .binary)
            self.init(message: String(localized: "单页内容超过 \(size) 上限，无法读取"), retry: false, external: true)
        default:
            self.init(message: String(localized: "读取失败：\(error.localizedDescription)"), retry: true, external: false)
        }
    }
}

/// A Markdown file split into its frontmatter and body. Flat `key: value`
/// frontmatter shows as fields; anything richer stays as written.
struct MarkdownDocument {
    var fields: [(key: String, value: String)] = []
    var rawFrontmatter: String?
    var body: String

    init(_ text: String) {
        body = text
        let lines = text.components(separatedBy: "\n")
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(where: { $0 == "---" || $0 == "..." }) else { return }
        let front = lines[1..<end].filter { !$0.trimmed.isEmpty }
        body = lines[(end + 1)...].joined(separator: "\n")
        let pairs = front.compactMap { line -> (key: String, value: String)? in
            guard !line.hasPrefix(" "), !line.hasPrefix("-"), let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]).trimmed, String(line[line.index(after: colon)...]).trimmed)
        }
        if pairs.count == front.count, Set(pairs.map(\.key)).count == pairs.count { fields = pairs } else { rawFrontmatter = front.joined(separator: "\n") }
    }
}

// MARK: Renderers

/// An image fit to the width (small ones stay at their size), pinch to zoom, double tap to toggle.
struct ZoomableImage: View {
    let url: URL
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                ZoomingImageView(image: image).ignoresSafeArea(edges: .bottom)
            } else if failed {
                ContentUnavailableView("无法显示这张图片", systemImage: "photo")
            } else {
                ProgressView()
            }
        }
        .task {
            let url = url
            let decoded = await Task.detached(priority: .userInitiated) { Self.decode(url) }.value
            image = decoded
            failed = decoded == nil
        }
    }

    /// Downsampled: a camera photo decoded whole costs hundreds of megabytes on a phone.
    nonisolated static func decode(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }
}

private struct ZoomingImageView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> FittingScrollView {
        let view = FittingScrollView()
        view.delegate = context.coordinator
        view.maximumZoomScale = 8
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false
        view.contentInsetAdjustmentBehavior = .never
        view.imageView.image = image
        view.imageView.sizeToFit()
        view.addSubview(view.imageView)
        view.contentSize = image.size
        context.coordinator.view = view
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.toggleZoom(_:)))
        tap.numberOfTapsRequired = 2
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: FittingScrollView, context: Context) {}

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var view: FittingScrollView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { view?.imageView }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { view?.center() }

        @objc func toggleZoom(_ gesture: UITapGestureRecognizer) {
            guard let view else { return }
            view.setZoomScale(view.zoomScale > view.minimumZoomScale ? view.minimumZoomScale : min(view.minimumZoomScale * 2.5, view.maximumZoomScale), animated: true)
        }
    }

    final class FittingScrollView: UIScrollView {
        let imageView = UIImageView()
        private var fittedWidth: CGFloat = 0

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.width > 0, bounds.width != fittedWidth, let image = imageView.image, image.size.width > 0 {
                fittedWidth = bounds.width
                // Fit the width, but never enlarge a small image.
                let fit = min(1, bounds.width / image.size.width)
                minimumZoomScale = fit
                zoomScale = fit
            }
            center()
        }

        func center() {
            let frame = imageView.frame
            imageView.frame.origin = CGPoint(x: max(0, (bounds.width - frame.width) / 2), y: max(0, (bounds.height - frame.height) / 2))
        }
    }
}

/// SVG and animated GIF: an `<img>` in a web view with scripts off, so an SVG's own script never runs.
struct InlineImageWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        if let data = try? Data(contentsOf: url) {
            let type = url.pathExtension.lowercased() == "svg" ? "image/svg+xml" : "image/gif"
            view.loadHTMLString("""
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
            <body style="margin:12px;display:flex;justify-content:center"><img style="max-width:100%;height:auto" src="data:\(type);base64,\(data.base64EncodedString())">
            """, baseURL: nil)
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// PDFKit: selectable text, pinch zoom, continuous pages.
struct PDFPreview: View {
    let url: URL
    @State private var document: PDFDocument?
    @State private var failed = false

    var body: some View {
        Group {
            if let document {
                if document.isLocked {
                    ContentUnavailableView("此 PDF 需要密码，暂不支持预览", systemImage: "lock.doc")
                } else {
                    PDFKitView(document: document).ignoresSafeArea(edges: .bottom)
                }
            } else if failed {
                ContentUnavailableView("无法显示 PDF", systemImage: "doc.richtext")
            } else {
                ProgressView()
            }
        }
        .task {
            let url = url
            let opened = await Task.detached(priority: .userInitiated) { PDFDocument(url: url) }.value
            document = opened
            failed = opened == nil
        }
    }
}

private struct PDFKitView: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = UIColor(named: "Background") ?? .systemBackground
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
}

/// One file in the system's Quick Look viewer, inside the page instead of over it: Word,
/// Excel, PowerPoint, iWork, audio and video read here as they do in Files.
struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Source { Source(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        controller.reloadData()
    }

    final class Source: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Bind the Office smoke to the mounted model. Review the screenshot separately.
enum OfficePreviewCheck {
    static var path: String? {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "dshOpen") == "officepreview",
              let token = defaults.string(forKey: "dshOfficeRun"), UUID(uuidString: token) != nil,
              let format = defaults.string(forKey: "dshOfficeFormat"), ["docx", "xlsx", "pptx"].contains(format)
        else { return nil }
        return "/home/dsh/office-preview-\(token)/edited.\(format)"
    }

    static func recordContent(_ url: URL, document: OfficeDocument) {
        guard let path, url == EnginePaths.real(path) else { return }
        let line: String
        switch document {
        case .sheets(let sheets):
            guard let first = sheets.first else { return }
            let values = (2...4).map { first.values[OfficeSheet.Address($0, 1)] ?? "" }
            line = "worksheet " + values.joined(separator: " ")
        case .slides(let slides):
            guard let first = slides.first else { return }
            let text = first.items.map { $0.text }.joined()
            line = "slide \(first.number) images \(first.items.filter { $0.image != nil }.count) " + text
        }
        try? Data((line + "\n").utf8).write(to: url.appendingPathExtension("mounted"), options: .atomic)
    }

    static func recordMounted(_ url: URL) {
        guard let path, url == EnginePaths.real(path) else { return }
        let marker = url.appendingPathExtension("mounted")
        try? Data("workspace-stat-and-quick-look-mount\n".utf8).write(to: marker, options: .atomic)
    }
}
#endif
