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

    struct Stamp: Equatable {
        let inode: UInt64
        let seconds: Int
        let nanoseconds: Int
        let size: Int64
    }

    func stamp(_ key: String) throws -> Stamp? {
        let file = try entry(key)
        guard try hasDirectory(), try exists(file, regular: true) else { return nil }
        var info = stat()
        guard file.path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return nil }
        return Stamp(inode: info.st_ino, seconds: info.st_mtimespec.tv_sec,
                     nanoseconds: info.st_mtimespec.tv_nsec, size: info.st_size)
    }

    func stamps() throws -> [String: Stamp] {
        let names = try keys()
        guard names.count <= Self.maxKeys else { throw CocoaError(.fileReadCorruptFile) }
        var stamps: [String: Stamp] = [:]
        for key in names { stamps[key] = try stamp(key) }
        return stamps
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

/// State belongs to the open WebView's message handler, never to the app ID globally.
struct MiniAppStorageChanges {
    private var known: [String: MiniAppStorage.Stamp]?
    private var lastInspectedKey: String?

    mutating func reply(to body: Any, storage: MiniAppStorage) throws -> String {
        let request = body as? [String: Any]
        let method = request?["method"] as? String
        switch method {
        case "watch":
            known = try storage.stamps()
            lastInspectedKey = nil
            return "null"
        case "changes":
            guard let before = known else { return "[]" }
            let now = try storage.stamps()
            var events: [String] = []
            let changed = Set(before.keys).union(now.keys).sorted().filter { before[$0] != now[$0] }
            let start = lastInspectedKey.flatMap { cursor in changed.firstIndex { $0 > cursor } } ?? 0
            for key in (changed[start...] + changed[..<start]).prefix(2) {
                // Rotate even on corrupt entries, so neither a hot key nor a broken
                // file can monopolize the two reads allowed per request.
                lastInspectedKey = key
                guard let value = try? (storage.read(key) ?? "null") else { continue }
                do {
                    guard try storage.stamp(key) == now[key] else { continue }
                } catch { continue }
                let encodedKey = String(decoding: try JSONEncoder().encode(key), as: UTF8.self)
                events.append("{\"key\":\(encodedKey),\"value\":\(value)}")
                known?[key] = now[key]
            }
            return "[" + events.joined(separator: ",") + "]"
        default:
            let result = try storage.reply(to: body)
            if known != nil, method == "set" || method == "remove", let key = request?["key"] as? String {
                known?[key] = try? storage.stamp(key)
            }
            return result
        }
    }
}
