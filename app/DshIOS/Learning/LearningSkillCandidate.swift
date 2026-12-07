import CryptoKit
import Darwin
import Foundation

/// Native review of untrusted staged content. Approval writes the exact bytes
/// shown in the review, through the existing user skill catalog.
struct LearningSkillCandidate: Identifiable, Sendable {
    let id: String
    let name: String
    let preview: String

    private struct Record: Decodable {
        let version: Int
        let skill: Skill
    }

    private struct Skill: Decodable {
        let name: String
        let description: String
        let whenToUse: String?
        let body: String
    }

    private static let maxRecordBytes = 1_048_576

    private struct Publication: Codable, Equatable {
        let device: Int64
        let inode: UInt64
        let birthSeconds: Int64
        let birthNanos: Int64
        let digest: String

        init(_ info: stat, bytes: Data) {
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
            birthSeconds = Int64(info.st_birthtimespec.tv_sec)
            birthNanos = Int64(info.st_birthtimespec.tv_nsec)
            digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    // Native receipts have a separate suffix; the engine's internal receipt format differs.
    private func receipt(for source: URL) -> URL { source.appendingPathExtension("native-publication") }

    private func publication(at url: URL) throws -> Publication {
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var file = stat()
        let expected = Data(preview.utf8)
        guard fstat(fd, &file) == 0, (file.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), file.st_size == Int64(expected.count),
              let bytes = try handle.read(upToCount: expected.count + 1), bytes == expected else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Publication(file, bytes: bytes)
    }

    private func approvedPublication(from source: URL) throws -> Publication {
        let path = receipt(for: source)
        let fd = path.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var file = stat()
        guard fstat(fd, &file) == 0, (file.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), file.st_size <= 1_024,
              let bytes = try handle.read(upToCount: 1_025), bytes.count <= 1_024 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(Publication.self, from: bytes)
    }

    private func installedFile(in catalog: URL) throws -> URL {
        let folder = catalog.appendingPathComponent(name, isDirectory: true)
        for dir in [catalog, folder] {
            let values = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { throw CocoaError(.fileReadCorruptFile) }
        }
        return folder.appendingPathComponent("SKILL.md")
    }

    func canWithdraw(from catalog: URL, source: URL) -> Bool {
        guard let expected = try? approvedPublication(from: source), let file = try? installedFile(in: catalog) else { return false }
        return (try? publication(at: file)) == expected
    }

    /// Remove discovery without deleting bytes. If the path changed during the
    /// move, restore it without replacing any file that appeared in the meantime.
    func withdraw(from catalog: URL, source: URL) throws {
        let current = try Self.read(source)
        guard current.id == id, current.preview.utf8.elementsEqual(preview.utf8) else { throw CocoaError(.fileReadCorruptFile) }
        let expected = try approvedPublication(from: source)
        let file = try installedFile(in: catalog)
        guard try publication(at: file) == expected else { throw CocoaError(.fileReadCorruptFile) }
        let folder = file.deletingLastPathComponent()
        let archived = source.deletingLastPathComponent().appendingPathComponent(".withdrawn-\(id)-\(UUID().uuidString)")
        func moveExclusive(_ from: URL, _ to: URL) throws {
            let result = from.path.withCString { src in
                to.path.withCString { dst in renameatx_np(AT_FDCWD, src, AT_FDCWD, dst, UInt32(RENAME_EXCL)) }
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        try moveExclusive(file, archived)
        guard (try? publication(at: archived)) == expected else {
            try moveExclusive(archived, file)
            throw CocoaError(.fileReadCorruptFile)
        }
        // The old receipt cannot match a replacement inode. Leave it in place
        // so a late withdrawal cannot unlink a newer approval's receipt.
        _ = folder.path.withCString { rmdir($0) }
    }

    static func read(_ url: URL) throws -> Self {
        let id = url.deletingPathExtension().lastPathComponent
        guard url.pathExtension == "json", id.utf8.count == 64,
              id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Bind the size and type check to the opened descriptor. A path-level
        // check followed by a second open can race a symlink or blocking FIFO.
        let directory = url.deletingLastPathComponent()
        let parent = directory.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard parent >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        defer { _ = Darwin.close(parent) }
        let fd = url.lastPathComponent.withCString { openat(parent, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var file = stat()
        guard fstat(fd, &file) == 0, (file.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              file.st_size > 0, file.st_size <= Int64(maxRecordBytes) else { throw CocoaError(.fileReadCorruptFile) }
        let data = try handle.read(upToCount: maxRecordBytes + 1) ?? Data()
        guard Int64(data.count) == file.st_size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == id else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let record = try JSONDecoder().decode(Record.self, from: data)
        let skill = record.skill
        guard record.version == 1, LearningSkillRules.isValidName(skill.name),
              skill.name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              !skill.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !skill.description.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !(skill.whenToUse?.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) ?? false),
              skill.description.unicodeScalars.count <= 500, (skill.whenToUse?.unicodeScalars.count ?? 0) <= 1024,
              !skill.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              skill.body.unicodeScalars.count <= 100_000 else { throw CocoaError(.fileReadCorruptFile) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func scalar(_ value: String) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        var lines = ["---", "name: \(skill.name)", "description: \(try scalar(skill.description))"]
        if let condition = skill.whenToUse, !condition.isEmpty { lines.append("whenToUse: \(try scalar(condition))") }
        // Ownership markers belong to the existing Learning editor. A reviewed
        // file is intentionally read-only there, just like other imported skills.
        lines += ["---", "", skill.body.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression), ""]
        return Self(id: id, name: skill.name, preview: lines.joined(separator: "\n"))
    }

    static func files(in directory: URL) throws -> [URL] {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw CocoaError(.fileReadCorruptFile) }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && $0.deletingPathExtension().lastPathComponent.utf8.count == 64 }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func publish(into catalog: URL, source: URL) throws {
        let current = try Self.read(source)
        guard current.id == id, current.preview.utf8.elementsEqual(preview.utf8) else { throw CocoaError(.fileReadCorruptFile) }
        let manager = FileManager.default
        try manager.createDirectory(at: catalog, withIntermediateDirectories: true)
        let values = try catalog.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw CocoaError(.fileWriteInvalidFileName) }
        let reserved = try manager.contentsOfDirectory(atPath: catalog.path)
        guard !reserved.contains(where: { let key = $0.lowercased(); return key == name || key == "\(name).md" }) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let folder = catalog.appendingPathComponent(name, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let temporary = folder.appendingPathComponent(".approval-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: temporary) }
        let receiptFile = receipt(for: source)
        var receiptWritten = false
        do {
            try Data(preview.utf8).write(to: temporary, options: .withoutOverwriting)
            let publication = try publication(at: temporary)
            // The catalog folder reservation serializes publication for this name.
            // Replace a stale receipt left behind by an earlier unsuccessful publish.
            try JSONEncoder().encode(publication).write(to: receiptFile, options: .atomic)
            receiptWritten = true
            // A hard link publishes the complete file with no overwrite on a race.
            try manager.linkItem(at: temporary, to: folder.appendingPathComponent("SKILL.md"))
        } catch {
            if receiptWritten { try? manager.removeItem(at: receiptFile) }
            try? manager.removeItem(at: temporary)
            // Never recursively remove a directory another writer may now use.
            _ = folder.path.withCString { rmdir($0) }
            throw error
        }
    }
}
