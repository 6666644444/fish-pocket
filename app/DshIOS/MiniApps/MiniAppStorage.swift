import Darwin
import Foundation

/// Bounded app-local data for the native SDK. Hidden files are never published.
struct MiniAppStorage {
    let appFolder: URL
    static let maxBytes = 256 * 1024
    static let maxKeys = 64
    static let folderName = ".sdk-storage"

    private var directory: URL { appFolder.appendingPathComponent(Self.folderName, isDirectory: true) }

    static func validKey(_ key: String) -> Bool {
        (1...80).contains(key.utf8.count) && key.range(of: #"\A[a-zA-Z0-9_][a-zA-Z0-9_.-]*\z"#, options: .regularExpression) != nil
    }

    private func exists(_ url: URL, regular: Bool) throws -> Bool {
        var info = stat()
        let status = url.path.withCString { lstat($0, &info) }
        if status != 0 {
            let code = errno
            if code == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(regular ? S_IFREG : S_IFDIR) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return true
    }

    private func entry(_ key: String) throws -> URL {
        guard Self.validKey(key) else { throw CocoaError(.fileWriteInvalidFileName) }
        return directory.appendingPathComponent(key + ".json")
    }

    private func hasDirectory() throws -> Bool {
        guard try exists(appFolder, regular: false) else { throw CocoaError(.fileNoSuchFile) }
        return try exists(directory, regular: false)
    }

    func keys() throws -> [String] {
        guard try hasDirectory() else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).compactMap { file in
            let key = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "json", Self.validKey(key), (try? exists(file, regular: true)) == true else { return nil }
            return key
        }.sorted()
    }

    func read(_ key: String) throws -> String? {
        let file = try entry(key)
        guard try hasDirectory() else { return nil }
        let fd = file.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        if fd < 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              let data = try handle.read(upToCount: Self.maxBytes + 1), data.count <= Self.maxBytes,
              let json = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return json
    }

    func write(_ key: String, json: String) throws {
        let file = try entry(key)
        guard json.utf8.count <= Self.maxBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        let data = Data(json.utf8)
        _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        if try !hasDirectory() { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        if try !exists(file, regular: true), try keys().count >= Self.maxKeys { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: file, options: .atomic)
    }

    func remove(_ key: String) throws {
        let file = try entry(key)
        if try hasDirectory(), try exists(file, regular: true) { try FileManager.default.removeItem(at: file) }
    }

    /// The wrapper distinguishes a missing key from a malformed call and
    /// passes JSON text without converting large numbers through NSNumber.
    func reply(to body: Any) throws -> String {
        guard let request = body as? [String: Any], let method = request["method"] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if method == "keys" { return String(decoding: try JSONEncoder().encode(keys()), as: UTF8.self) }
        guard let key = request["key"] as? String else { throw CocoaError(.fileWriteInvalidFileName) }
        switch method {
        case "get": return try read(key) ?? "null"
        case "set":
            guard let json = request["json"] as? String else { throw CocoaError(.fileReadCorruptFile) }
            try write(key, json: json)
        case "remove": try remove(key)
        default: throw CocoaError(.featureUnsupported)
        }
        return "null"
    }
}
