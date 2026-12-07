import SwiftUI

/// 「导出日志」: the engine zips this session, its sub-sessions and attachments
/// (`api/session.export`); here the ZIP lands in a temporary file to share.
struct SessionLogExportSheet: View {
    let sessionId: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var file: URL?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Text(file != nil ? "导出已就绪" : failure != nil ? "导出失败" : "正在导出会话")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if file == nil && failure == nil { ProgressView().controlSize(.small) }
            }
            Group {
                if let failure {
                    Text(failure)
                } else if file != nil {
                    Text("日志可能含有隐私信息，分享前请先检查，只发给你信任的人。")
                } else {
                    Text("正在打包当前会话、子会话和附件。")
                }
            }
            .font(.subheadline)
            .foregroundStyle(Palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("关闭") { dismiss() }.buttonStyle(.capsule(.secondary))
                if let file {
                    ShareButton({ [file] }) { Text("分享") }.buttonStyle(.capsule())
                }
            }
        }
        .padding(EdgeInsets(top: 28, leading: 22, bottom: 22, trailing: 22))
        .fittedSheet()
        .task { await export() }
        .onDisappear { if let file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) } }
    }

    private func export() async {
        var components = URLComponents(url: app.client.origin.appendingPathComponent("api/session.export"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "sessionId", value: sessionId), URLQueryItem(name: "includeDescendants", value: "true")]
        do {
            let (temporary, response) = try await app.client.session.download(for: app.client.request(components.url!))
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                let body = (try? Data(contentsOf: temporary)).flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
                failure = body?["error"]["message"].string ?? String(localized: "无法开始导出")
                Haptics.error()
                return
            }
            file = try Self.stageDownload(temporary, sessionId: sessionId)
            Haptics.success()
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
            Haptics.error()
        }
    }

    /// Each export sheet owns its own directory. Two windows can export the
    /// same session without replacing each other's archive or deleting it on close.
    static func stageDownload(_ download: URL, sessionId: String, temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let files = FileManager.default
        let folder = temporaryDirectory.appendingPathComponent("session-export-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let safeId = sessionId.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }.reduce(into: "") { $0.append($1) }
        let target = folder.appendingPathComponent("dsh-session-\(safeId).zip")
        do {
            try files.moveItem(at: download, to: target)
            return target
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }
}
