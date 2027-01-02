import SwiftUI
import UniformTypeIdentifiers

struct MigrationPage: View {
    @State private var manager = MigrationManager.shared
    @State private var request: RecoveryPicker.Request?
    @State private var showingPicker = false
    @State private var selected: MigrationRestore.Mode?
    @State private var confirmingUndo = false

    var body: some View {
        Form {
            if let preview = manager.preview, let receipt = manager.receipt {
                RecoveryPreview(plan: preview, receipt: receipt, choose: { selected = $0 }, cancel: manager.dismissPreview)
                    .disabled(manager.busy)
            } else {
                recovery
                if !manager.pending {
                    restoreOptions
                    backupOptions
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if manager.busy || manager.status != nil {
                HStack(spacing: 12) {
                    if manager.busy { ProgressView().accessibilityLabel("备份或恢复正在进行") }
                    if let text = manager.status {
                        Text(verbatim: text).font(.callout).fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                    if manager.busy {
                        Button("取消", role: .cancel) { manager.interrupt() }
                    }
                }
                .padding(.horizontal).padding(.vertical, 10)
                .background(.regularMaterial)
            }
        }
        .onDisappear { manager.leavePreview() }
        .sheet(item: Binding(get: { showingPicker ? request : nil },
                             set: { showingPicker = $0 != nil }), onDismiss: {
            if !showingPicker { endPick() }
        }) { current in
            RecoveryPicker(request: current) {
                guard request === current else { return }
                showingPicker = false
                // Process the delegate's URL even if SwiftUI delays onDismiss.
                // endPick consumes a request once, including a swipe to dismiss.
                endPick()
            }
        }
        .navigationTitle("全量数据备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .alert("确认恢复", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
               presenting: selected) { mode in
            Button(role: .destructive) { manager.start(.apply(mode)) } label: { Text(mode.label) }
            Button("取消", role: .cancel) {}
        } message: { mode in
            if mode == .replace {
                Text("恢复将替换本机数据，当前数据会保留为回滚副本。请先备份最近的更改。")
            } else {
                Text("切换前自动保存本机快照。重启后可切回上一份数据，部分凭据需重新配置。")
            }
        }
        .alert("切回上一次的数据？", isPresented: $confirmingUndo) {
            Button("切回上一次的数据", role: .destructive) { manager.start(.undo) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("下次启动时交换两份数据。当前目录会保留，之后仍能切回来。")
        }
        .sheet(item: Binding(get: { manager.export }, set: { if $0 == nil { manager.exported(false) } })) { item in
            BackupExporter(url: item.url) { manager.exported($0) }
        }
    }

    private func pick(_ kind: RecoveryPicker.Kind) {
        guard request == nil, let next = manager.beginPick(kind) else { return }
        request = next
        showingPicker = true
    }

    private func endPick() {
        guard let request else { return }
        self.request = nil
        manager.endPick(request)
    }

    private var restoreOptions: some View {
        Section {
            Button { pick(.zip) } label: {
                Label("从 ZIP 恢复", systemImage: "arrow.counterclockwise")
            }
            Button { pick(.restoreFolder) } label: {
                Label("从文件夹读取 ZIP", systemImage: "folder")
            }
            HStack {
                Label("粘贴备份 ZIP", systemImage: "doc.on.clipboard")
                Spacer()
                PasteButton(supportedContentTypes: [.zip]) { providers in
                    manager.paste(providers)
                }
            }
        } header: {
            Text("选择 ZIP 先预览，确认后才会安排切换。")
                .textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("可以在“文件”中长按 ZIP，选“拷贝”，再回到这里粘贴。选择文件夹时，里面的 ZIP 会变灰。直接点右上角“打开”。")
                Text("仅导入你信任的备份，恢复的技能和工作区可能包含可执行代码。")
                Text("恢复完成后将保留上一个数据目录。请确保设备有足够空间。")
            }
        }
        .disabled(manager.locked)
    }

    @ViewBuilder private var recovery: some View {
        if manager.pending || manager.hasSnapshot || manager.canUndo {
            Section {
                if manager.pending {
                    Text("完全退出 Fish 并重新打开以完成恢复。重启前的新更改不会合并。")
                        .foregroundStyle(.secondary)
                    Button("取消本次切换") { manager.cancelPending() }
                }
                if manager.hasSnapshot {
                    Button { manager.shareSnapshot() } label: {
                        Label("导出恢复前的本机快照", systemImage: "square.and.arrow.up")
                    }
                }
                if manager.canUndo {
                    Button { confirmingUndo = true } label: {
                        Label("切回上一次的数据", systemImage: "clock.arrow.circlepath")
                    }
                }
            } header: {
                Text("恢复保护")
            } footer: {
                Text("只保留最近一次恢复前的快照和上一个数据目录。卸载应用会删除它们，请另存到可信位置。")
            }
            .disabled(manager.busy || manager.export != nil)
        }
    }

    @ViewBuilder private var backupOptions: some View {
        @Bindable var model = manager
        Section {
            Button { manager.start(.export) } label: {
                Label("导出备份到“文件”", systemImage: "square.and.arrow.up")
            }
        } header: {
            Text("备份聊天、Bot、群聊、学习资料、技能、附件和工作区。ZIP 未加密，请只存到你信任的位置。")
                .textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("不包含钥匙串、模型密钥配置、缓存、日志和符号链接。聊天与工作区文件仍可能含私人信息。")
                Text("跨证书恢复后，请重新填写语音、知识库和模型等凭据，并检查偏好开关。")
                Text("仅支持标准 ZIP，单包上限 4 GB，最多 60,000 个条目。")
            }
        }
        .disabled(manager.locked)
        Section {
            Button { pick(.backupFolder) } label: {
                if manager.folder == nil {
                    Label("选择外部文件夹", systemImage: "folder.badge.plus")
                } else {
                    LabeledContent("重新选择文件夹") { Text(verbatim: manager.folder ?? "") }
                }
            }
            if manager.needsFolder {
                Text("文件夹权限已失效，请重新选择。").foregroundStyle(.orange)
            }
            Picker("备份周期", selection: $model.days) {
                Text("关闭").tag(0)
                Text("每天").tag(1)
                Text("每 3 天").tag(3)
                Text("每周").tag(7)
            }
            .disabled(manager.folder == nil && manager.days == 0)
            Button("立即备份到此目录") { manager.start(.save) }
                .disabled(manager.folder == nil || manager.needsFolder)
            if let date = manager.lastAttempt {
                LabeledContent("上次自动备份") { Text(date.formatted(date: .abbreviated, time: .shortened)) }
                if let result = manager.lastResult {
                    LabeledContent("上次自动备份结果") { Text(verbatim: result) }
                }
            } else {
                Text("尚未自动备份").foregroundStyle(.secondary)
            }
        } header: {
            Text("定时备份")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("仅在 Fish 位于前台且空闲时执行。请选择应用外的文件夹。只保留最近三份自动备份。")
                Text("仅限前台，失败后至少一小时再重试。")
            }
        }
        .disabled(manager.locked)
    }
}

private extension MigrationRestore.Mode {
    var label: LocalizedStringKey {
        switch self {
        case .backupFirst: return "以备份为主，保留本机独有聊天"
        case .deviceFirst: return "以本机为主，补充备份独有聊天"
        case .replace: return "仅恢复备份，不合并"
        }
    }
}

private struct RecoveryPreview: View {
    let plan: MigrationRestore
    let receipt: RecoveryImport.Receipt
    let choose: (MigrationRestore.Mode) -> Void
    let cancel: () -> Void

    var body: some View {
        Section {
            LabeledContent("备份文件") { Text(verbatim: receipt.name).lineLimit(3) }
            Text(verbatim: receipt.fingerprint.label)
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).textSelection(.enabled)
            if let modified = plan.sourceModified {
                LabeledContent("文件修改时间") { Text(modified.formatted(date: .abbreviated, time: .shortened)) }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("内容")
                    Text("本机").gridColumnAlignment(.trailing)
                    Text("备份").gridColumnAlignment(.trailing)
                }
                .foregroundStyle(.secondary)
                counts("聊天记录", \.sessions)
                counts("Bot", \.bots)
                counts("群聊", \.rooms)
                optionalCounts("学习笔记", \.notes)
                optionalCounts("研究报告", \.reports)
                counts("文件", \.files)
                GridRow {
                    Text("数据大小")
                    Text(ByteCountFormatter.string(fromByteCount: Int64(plan.current.bytes), countStyle: .file))
                    Text(ByteCountFormatter.string(fromByteCount: Int64(plan.incoming.bytes), countStyle: .file))
                }
            }
            .font(.subheadline.monospacedDigit())
            LabeledContent("同编号聊天") { Text(plan.commonSessions, format: .number) }
            LabeledContent("同编号 Bot") { Text(plan.commonBots, format: .number) }
        } header: {
            Text("恢复预览")
        } footer: {
            Text("聊天数包含内部会话。同编号的聊天和 Bot 只使用主版本，消息不会拼接。")
        }
        Section {
            if plan.canKeepBackup { option(.backupFirst) }
            if plan.canKeepDevice { option(.deviceFirst) }
            if !plan.canKeepBackup || !plan.canKeepDevice {
                Text("部分合并方式不兼容，已停用。请保留两份备份。").foregroundStyle(.orange)
            }
        } header: {
            Text("选择主版本")
        } footer: {
            Text("保留主版本的绑定、设置和共享记忆。另一边仅补入独有聊天、关联 Bot 和附件。两边都有学习库时，另一份另存为学习备份。")
            Text("以备份为主或只恢复备份时，心跳观察和投递需重新授权。")
        }
        Section {
            Button(role: .destructive) { choose(.replace) } label: { Text(MigrationRestore.Mode.replace.label) }
            Button("取消", role: .cancel, action: cancel)
        } footer: {
            Text("切换前自动保存本机快照。重启后可切回上一份数据，部分凭据需重新配置。")
        }
    }

    private func counts(_ title: LocalizedStringKey, _ key: KeyPath<MigrationChats.Summary, Int>) -> some View {
        GridRow {
            Text(title)
            Text(plan.current[keyPath: key], format: .number)
            Text(plan.incoming[keyPath: key], format: .number)
        }
    }

    private func optionalCounts(_ title: LocalizedStringKey, _ key: KeyPath<MigrationChats.Summary, Int?>) -> some View {
        GridRow {
            Text(title)
            Text(verbatim: plan.current[keyPath: key]?.formatted() ?? "—")
            Text(verbatim: plan.incoming[keyPath: key]?.formatted() ?? "—")
        }
    }

    private func option(_ mode: MigrationRestore.Mode) -> some View {
        Button { choose(mode) } label: { Text(mode.label) }
    }
}

/// Export an existing file without materializing a multi-gigabyte FileDocument.
private struct BackupExporter: UIViewControllerRepresentable {
    let url: URL
    let done: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let done: (Bool) -> Void
        init(_ done: @escaping (Bool) -> Void) { self.done = done }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done(false) }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(!urls.isEmpty) }
    }
}
