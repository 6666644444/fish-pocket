import CryptoKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceCheckpointPage: View {
    @State private var checkpoint: WorkspaceCheckpointDocument?
    @State private var importing = false
    @State private var exporting = false
    @State private var saving = false
    @State private var feedback: String?

    var body: some View {
        List {
            Section {
                Button("选择文件并保存检查点") { importing = true }
                    .disabled(saving)
                if let checkpoint {
                    LabeledContent("文件", value: checkpoint.name)
                    LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: Int64(checkpoint.bytes.count), countStyle: .file))
                    LabeledContent("SHA-256") {
                        Text(checkpoint.digest).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    Button("导出恢复副本") { exporting = true }.disabled(saving)
                    Button("删除检查点", role: .destructive) { perform {
                        try FileManager.default.removeItem(at: Self.store)
                        self.checkpoint = nil
                    } }.disabled(saving)
                }
            } footer: {
                Text("只保存最近一次手动选择的文件（最多 256 KiB）。导出的是独立副本；可以在“文件”中与当前版本比较。")
            }
            if let feedback { Section { Text(feedback).foregroundStyle(.secondary) } }
        }
        .navigationTitle("文件检查点")
        .navigationBarTitleDisplayMode(.inline)
        .task { perform { checkpoint = try WorkspaceCheckpointDocument.load(Self.store) } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url):
                let store = Self.store
                saving = true
                feedback = nil
                Task { @MainActor in
                    defer { saving = false }
                    do {
                        checkpoint = try await Task.detached(priority: .userInitiated) {
                            let document = try WorkspaceCheckpointDocument.read(url)
                            try document.save(store)
                            return document
                        }.value
                    } catch { feedback = error.localizedDescription }
                }
            case .failure(let error):
                feedback = error.localizedDescription
            }
        }
        .fileExporter(isPresented: $exporting, document: checkpoint, contentType: .data,
                      defaultFilename: checkpoint.map { "恢复副本-\($0.name)" } ?? "恢复副本") { result in
            perform {
                _ = try result.get()
                feedback = "已导出副本。"
            }
        }
    }

    private static var store: URL {
        EnginePaths.data.appendingPathComponent("workspace-checkpoint.json", isDirectory: false)
    }

    private func perform(_ operation: () throws -> Void) {
        feedback = nil
        do { try operation() } catch { feedback = error.localizedDescription }
    }
}

struct WorkspaceCheckpointDocument: FileDocument, Codable, Sendable {
    static let readableContentTypes: [UTType] = [.data]
    static let limit = 256 * 1024
    let name: String
    let bytes: Data
    let digest: String

    enum Invalid: LocalizedError {
        case file, record
        var errorDescription: String? {
            switch self {
            case .file: "请选择不超过 256 KiB 的普通文件。"
            case .record: "检查点校验失败，无法使用这份副本。"
            }
        }
    }

    init(name: String, bytes: Data) {
        self.name = name
        self.bytes = bytes
        digest = Self.hash(bytes)
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents, contents.count <= Self.limit else { throw Invalid.file }
        self.init(name: configuration.file.preferredFilename ?? "文件", bytes: contents)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard bytes.count <= Self.limit, digest == Self.hash(bytes) else { throw Invalid.record }
        return FileWrapper(regularFileWithContents: bytes)
    }

    static func read(_ url: URL) throws -> Self {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        var coordinatorError: NSError?
        var captured: Result<Self, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinated in
            captured = Result {
                let values = try coordinated.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Invalid.file }
                return Self(name: url.lastPathComponent, bytes: try boundedRead(coordinated, limit: limit))
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let captured else { throw Invalid.file }
        return try captured.get()
    }

    func save(_ url: URL) throws {
        guard bytes.count <= Self.limit, digest == Self.hash(bytes) else { throw Invalid.record }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtection])
    }

    static func load(_ url: URL) throws -> Self? {
        // Only an absent file means there is no checkpoint. Open explicitly so
        // the result does not depend on Foundation's error mapping on iOS.
        let (fd, code) = url.withUnsafeFileSystemRepresentation { path -> (Int32, Int32) in
            guard let path else { return (-1, EINVAL) }
            let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            return (fd, fd < 0 ? errno : 0)
        }
        guard fd >= 0 else {
            if code == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw Invalid.record }
        let data = try boundedRead(handle, limit: 2 * limit)
        let item = try JSONDecoder().decode(Self.self, from: data)
        guard item.bytes.count <= limit, item.digest == hash(item.bytes) else { throw Invalid.record }
        return item
    }

    private static func boundedRead(_ url: URL, limit: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try boundedRead(handle, limit: limit)
    }

    private static func boundedRead(_ handle: FileHandle, limit: Int) throws -> Data {
        var bytes = Data()
        while bytes.count <= limit {
            guard let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - bytes.count)), !chunk.isEmpty else { break }
            bytes.append(chunk)
        }
        guard bytes.count <= limit else { throw Invalid.file }
        return bytes
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
