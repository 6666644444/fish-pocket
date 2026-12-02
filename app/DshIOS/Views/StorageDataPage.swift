import SwiftUI

/// 存储空间 → 对话数据: what the conversation itself takes, by file or by session. Size only for
/// now — neither attachments nor sessions can be deleted from the app yet, so the pages say what
/// they take, and the delete button says the rest is not there yet.
struct DataPage: View {
    @Environment(AppModel.self) private var app

    @State private var attachments: [StorageFootprint.StoredAttachment] = []
    @State private var sessions: [StoredSession] = []
    @State private var loading = true

    /// One session's record as the page lists it: the id the engine knows it by, the title the app
    /// shows for it, and what its file takes.
    struct StoredSession: Identifiable {
        let id: String
        let title: String
        let size: Int64
    }

    private var attachmentsTotal: Int64 { attachments.reduce(0) { $0 + $1.size } }
    private var sessionsTotal: Int64 { sessions.reduce(0) { $0 + $1.size } }

    var body: some View {
        List {
            Section {
                NavigationLink {
                    AttachmentSizesPage(items: attachments)
                } label: {
                    row("按文件大小排序",
                        detail: loading ? String(localized: "正在统计…") : String(localized: "\(attachments.count) 个文件"),
                        size: attachmentsTotal)
                }
                NavigationLink {
                    SessionSizesPage(rows: sessions)
                } label: {
                    row("按对话大小排序",
                        detail: loading ? String(localized: "正在统计…") : String(localized: "\(sessions.count) 个对话"),
                        size: sessionsTotal)
                }
            } footer: {
                Text("附件、会话记录和发出的动图是对话内容本身。删除还没有做，这里先看占用。")
            }
        }
        .navigationTitle("对话数据")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func row(_ title: LocalizedStringKey, detail: String, size: Int64) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Palette.ink)
                Text(detail).font(.caption).foregroundStyle(Palette.secondary)
            }
            Spacer(minLength: 8)
            Text(StorageFootprint.text(size))
                .foregroundStyle(Palette.secondary)
                .monospacedDigit()
        }
    }

    private func load() async {
        let scan = await StorageFootprint.StoredAttachment.scan()
        let footprints = await StorageFootprint.sessionSizes()
        let known = app.sessions
        attachments = scan
        sessions = footprints.map { footprint in
            StoredSession(id: footprint.id,
                          title: known[footprint.id]?.displayTitle ?? String(localized: "其他对话"),
                          size: footprint.size)
        }
        loading = false
    }
}

/// Every attachment on the phone, biggest first. The store keeps no file names, so a row is its
/// type and the first characters of its id.
struct AttachmentSizesPage: View {
    @Environment(AppModel.self) private var app
    let items: [StorageFootprint.StoredAttachment]

    var body: some View {
        List {
            if items.isEmpty {
                Section { Text("没有附件。").foregroundStyle(Palette.secondary) }
            } else {
                Section {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            Image(systemName: item.kind.symbol)
                                .font(.callout)
                                .foregroundStyle(Palette.secondary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.kind.title).foregroundStyle(Palette.ink)
                                Text(verbatim: String(item.name.prefix(8)) + "…")
                                    .font(.caption2)
                                    .foregroundStyle(Palette.faint)
                            }
                            Spacer(minLength: 8)
                            Text(StorageFootprint.text(item.size))
                                .foregroundStyle(Palette.secondary)
                                .monospacedDigit()
                        }
                    }
                } footer: {
                    Text("附件在库里没有文件名，只能看到类型和大小。删除还没有做。")
                }
            }
        }
        .navigationTitle("按文件大小排序")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("删除") { app.showToast(String(localized: "功能暂未实现，先看看占用")) }
            }
        }
    }
}

/// Every session's record, biggest first.
struct SessionSizesPage: View {
    @Environment(AppModel.self) private var app
    let rows: [DataPage.StoredSession]

    var body: some View {
        List {
            if rows.isEmpty {
                Section { Text("没有对话。").foregroundStyle(Palette.secondary) }
            } else {
                Section {
                    ForEach(rows) { row in
                        HStack(spacing: 8) {
                            Text(row.title)
                                .foregroundStyle(Palette.ink)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(StorageFootprint.text(row.size))
                                .foregroundStyle(Palette.secondary)
                                .monospacedDigit()
                        }
                    }
                } footer: {
                    Text("删除对话还没有做，这一页先只用来看。")
                }
            }
        }
        .navigationTitle("按对话大小排序")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("删除") { app.showToast(String(localized: "功能暂未实现，先看看占用")) }
            }
        }
    }
}
