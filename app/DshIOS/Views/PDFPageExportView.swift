import SwiftUI

struct PDFPageExportView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var selection: PDFPageExport.Selection?
    @State private var first = "1"
    @State private var last = ""
    @State private var request: ClosedRange<Int>?
    @State private var output: URL?
    @State private var failure: String?

    private var count: Int? { selection?.count }

    private var range: ClosedRange<Int>? {
        guard let count, let start = Int(first), let end = Int(last), start > 0, start <= end, end <= count else { return nil }
        return start ... end
    }

    var body: some View {
        NavigationStack {
            Form {
                if let count {
                    Section {
                        TextField("起始页", text: $first).keyboardType(.numberPad)
                        TextField("结束页", text: $last).keyboardType(.numberPad)
                    } footer: {
                        Text("原文件共有 \(count) 页。导出会生成一份新的 PDF。")
                    }
                    .disabled(request != nil || output != nil)
                } else if failure == nil {
                    ProgressView()
                }
                if let failure { Text(failure).foregroundStyle(.secondary) }
                if let output {
                    ShareButton({ [output] }) { Label("分享", systemImage: "square.and.arrow.up") }
                } else if request != nil {
                    ProgressView()
                } else if count != nil {
                    Button("导出") { request = range }.disabled(range == nil)
                }
            }
            .navigationTitle("导出 PDF 页面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .task {
            let source = url
            do {
                let inspected = try await Task.detached(priority: .userInitiated) { try PDFPageExport.inspect(source) }.value
                guard !Task.isCancelled else { return }
                selection = inspected
                last = String(inspected.count)
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .task(id: request) {
            guard let request, let selection else { return }
            let source = url
            failure = nil
            defer { self.request = nil }
            let worker = Task.detached(priority: .userInitiated) {
                try PDFPageExport.copy(from: source, selection: selection, pages: request)
            }
            do {
                let file = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                if Task.isCancelled { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                else { output = file }
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .onDisappear { if let output { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) } }
    }
}
