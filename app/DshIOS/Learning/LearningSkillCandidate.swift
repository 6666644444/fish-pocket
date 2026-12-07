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

    static func read(_ url: URL) throws -> Self {
        let id = url.deletingPathExtension().lastPathComponent
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.pathExtension == "json", id.utf8.count == 64,
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size <= maxRecordBytes else { throw CocoaError(.fileReadCorruptFile) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxRecordBytes + 1) ?? Data()
        guard data.count == size,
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
        guard !reserved.contains(name), !reserved.contains("\(name).md") else { throw CocoaError(.fileWriteFileExists) }
        let folder = catalog.appendingPathComponent(name, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let temporary = folder.appendingPathComponent(".approval-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: temporary) }
        do {
            try Data(preview.utf8).write(to: temporary, options: .withoutOverwriting)
            // A hard link publishes the complete file with no overwrite on a race.
            try manager.linkItem(at: temporary, to: folder.appendingPathComponent("SKILL.md"))
        } catch {
            try? manager.removeItem(at: temporary)
            // Never recursively remove a directory another writer may now use.
            _ = folder.path.withCString { rmdir($0) }
            throw error
        }
    }
}
