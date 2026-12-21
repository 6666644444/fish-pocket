import SwiftUI
import UniformTypeIdentifiers

struct MigrationPage: View {
    @State private var manager = MigrationManager.shared
    @State private var choosingFolder = false
    @State private var choosingZip = false
    @State private var selected: URL?

    var body: some View {
        @Bindable var model = manager
        Form {
            if manager.busy || manager.status != nil {
                Section {
                    HStack {
                        if manager.busy { ProgressView().accessibilityLabel("备份或恢复正在进行") }
                        if let text = manager.status { Text(verbatim: text) }
                    }
                    if manager.busy {
                        Button("取消", role: .cancel) { manager.interrupt() }
                    }
                }
            }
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
                Button { choosingFolder = true } label: {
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
            .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): manager.select(url)
                case .failure: manager.pickerFailed()
                }
            }
            Section {
                Button { choosingZip = true } label: {
                    Label("从 ZIP 恢复", systemImage: "arrow.counterclockwise")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("建议先导出当前数据，再选择备份包。")
                    Text("仅导入你信任的备份，恢复的技能和工作区可能包含可执行代码。")
                    Text("恢复完成后将保留上一个数据目录。请确保设备有足够空间。")
                }
            }
            .disabled(manager.locked)
            .fileImporter(isPresented: $choosingZip, allowedContentTypes: [.zip]) { result in
                switch result {
                case .success(let url): selected = url
                case .failure: manager.pickerFailed()
                }
            }
        }
        .navigationTitle("全量数据备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .alert("确认恢复", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
               presenting: selected) { url in
            Button("确认恢复", role: .destructive) { manager.start(.restore(url)) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("恢复将替换本机数据，当前数据会保留为回滚副本。请先备份最近的更改。")
        }
        .sheet(item: Binding(get: { manager.export }, set: { if $0 == nil { manager.exported(false) } })) { item in
            BackupExporter(url: item.url) { manager.exported($0) }
        }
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
