import Foundation
import SQLite3

/// Never transplant engine recovery commands or a second copy of its settings.
enum MigrationFiles {
    typealias Failure = FishArchive.Failure
    static let home = FishArchive.home
    static let learning = home + "/learning/learning.db"
    private static let fm = FileManager.default

    struct Source: Equatable {
        let name: String
        let directory: Bool
        let executable: Bool
        let bytes: Int
        let modified: Date?
        let inode: UInt64
    }

    static func include(_ path: String, directory: Bool, importing: Bool) -> Bool {
        let p = path.lowercased()
        guard p != RecoveryProfile.filename, !p.hasPrefix(RecoveryProfile.filename + "/") else { return false }
        let parts = p.components(separatedBy: "/")
        let name = parts.last ?? ""
        if parts.contains(where: { [".ictrl", ".ssh", ".gnupg", ".aws", ".git-credentials", ".netrc", ".npmrc",
                                    ".cache", ".ds_store", ".credentials", ".env"].contains($0)
            || $0.hasPrefix(".env.") || $0.hasPrefix(".credentials.") }) { return false }
        if p == "root/tmp" || p.hasPrefix("root/tmp/") || p.hasPrefix("root/var/tmp/") { return false }
        if parts.starts(with: ["root", "home", "dsh", ".ios"]), parts.count > 4 {
            let first = parts[4]
            if ["web-url", "debug", "cache", "logs", "fish-pocket-models.json"].contains(first) ||
                ["recovery", "last-good", "engine.log"].contains(where: first.hasPrefix) { return false }
        }
        if parts.starts(with: ["root", "home", "dsh", ".dsh"]), parts.count > 4 {
            let sub = Array(parts.dropFirst(4))
            let top = sub[0]
            if ["credentials", "logs", "cache", "tmp", "learning.db"].contains(top) { return false }
            // The engine recreates the managed links. Keep the editable
            // .firefly-chat/node_modules tree, including user dictionaries.
            if top == "profiles", sub.count > 2, sub[2] == "node_modules" { return false }
            if top == "bot", sub.count > 1 {
                let key = sub[1]
                if ["secret-files", "secret-refs", "logs", "cache"].contains(key) ||
                    ["secrets.json", "api-tokens", "api-endpoint", "api-config", "api-audit", "mcp.json"].contains(where: key.hasPrefix) { return false }
            }
            // Provider keys can be inline in patches, manifests and old copies.
            if !directory && (sub.count == 1 || (top == "profiles" && sub.count == 3)) {
                if [".yml", ".yaml", ".json", ".toml", ".ini", ".bak", ".recovery-"].contains(where: { name.contains($0) }) ||
                    name.hasPrefix(".anonymous-") || name.hasPrefix("credentials") { return false }
            }
        }
        if !parts.contains("workspace") && !parts.contains("documents") &&
            (name.hasSuffix(".log") || name.hasSuffix(".tmp") || name.hasSuffix(".lock") || name.hasSuffix(".pid")) { return false }
        if name.hasSuffix("-shm") { return false }
        if !importing && (name.hasSuffix("-wal") || name.hasSuffix("-journal")) { return false }
        return true
    }

    static func inventory(_ root: URL, importing: Bool = false) throws -> [Source] {
        var items = [Source]()
        var size = 0
        func walk(_ dir: URL, _ prefix: String) throws {
            for leaf in try fm.contentsOfDirectory(atPath: dir.path) {
                try Task.checkCancellation()
                let url = dir.appendingPathComponent(leaf)
                let path = prefix + leaf
                let attr = try fm.attributesOfItem(atPath: url.path)
                let kind = attr[.type] as? FileAttributeType
                let directory = kind == .typeDirectory
                guard directory || kind == .typeRegular,
                      include(path, directory: directory, importing: importing) else { continue }
                try FishArchive.checkName(path)
                let bytes = directory ? 0 : ((attr[.size] as? NSNumber)?.intValue ?? 0)
                guard bytes <= FishArchive.byteLimit - size, items.count < FishArchive.entryLimit else { throw Failure.limit }
                size += bytes
                let mode = (attr[.posixPermissions] as? NSNumber)?.intValue ?? 0
                items.append(Source(name: path, directory: directory, executable: mode & 0o111 != 0,
                                    bytes: bytes, modified: directory ? nil : attr[.modificationDate] as? Date,
                                    inode: (attr[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0))
                if directory { try walk(url, path + "/") }
            }
        }
        try walk(root, "")
        guard items.contains(where: { !$0.directory && $0.name.hasPrefix(home + "/") && $0.bytes > 0 &&
            !$0.name.hasSuffix("-wal") && !$0.name.hasSuffix("-journal") }) else { throw Failure.invalid }
        return items.sorted { $0.name < $1.name }
    }

    // Non-empty journals are part of the consistency fence but never
    // copied beside a snapshot. A read-only connection may create an empty WAL.
    static func observed(_ root: URL) throws -> [Source] {
        try inventory(root, importing: true).filter {
            $0.bytes > 0 || (!$0.name.hasSuffix("-wal") && !$0.name.hasSuffix("-journal"))
        }
    }

    private static func isDatabase(_ file: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try handle.read(upToCount: 16) == Data("SQLite format 3\0".utf8)
    }

    private static func open(_ url: URL, _ flags: Int32) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let path = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
        let status = sqlite3_open_v2(path.path, &handle, flags | SQLITE_OPEN_NOFOLLOW, nil)
        guard status == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure.database
        }
        sqlite3_busy_timeout(handle, 500)
        sqlite3_exec(handle, "PRAGMA trusted_schema=OFF", nil, nil, nil)
        return handle
    }

    private static func check(_ db: OpaquePointer, learning: Bool) throws {
        func scalar(_ query: String) throws -> String {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW, let str = sqlite3_column_text(statement, 0)
            else { throw Failure.database }
            return String(cString: str)
        }
        if learning {
            guard try scalar("PRAGMA application_id") == String(0x4c524e31) else { throw Failure.database }
        }
        guard try scalar("PRAGMA quick_check(1)") == "ok" else { throw Failure.database }
    }

    static func withSnapshot(_ item: Source, root: URL, work: URL, _ operation: (URL) throws -> Void) throws {
        let file = root.appendingPathComponent(item.name)
        guard file.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().appendingPathComponent(item.name).path,
              try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular else { throw Failure.busy }
        let isLearning = item.name.lowercased() == learning
        guard try isDatabase(file) else {
            guard !isLearning else { throw Failure.database }
            try operation(file)
            return
        }
        let temp = work.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { try? fm.removeItem(at: temp) }
        let src = try open(file, SQLITE_OPEN_READONLY)
        defer { sqlite3_close(src) }
        do {
            let dst = try open(temp, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            defer { sqlite3_close(dst) }
            guard let copy = sqlite3_backup_init(dst, "main", src, "main") else { throw Failure.database }
            let deadline = ProcessInfo.processInfo.systemUptime + 120
            var status: Int32 = SQLITE_OK
            while status == SQLITE_OK && !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
                status = sqlite3_backup_step(copy, 256)
            }
            let finish = sqlite3_backup_finish(copy)
            try Task.checkCancellation()
            guard status == SQLITE_DONE, finish == SQLITE_OK else { throw Failure.database }
            try check(dst, learning: isLearning)
        }
        try operation(temp)
    }

    /// Only touch staged files. Check a rescued SQLite database with its WAL
    /// present, then checkpoint its committed pages before activation.
    static func validate(_ root: URL) throws {
        let items = try inventory(root, importing: true)
        var databases = Set<String>()
        for item in items where !item.directory {
            try Task.checkCancellation()
            let file = root.appendingPathComponent(item.name)
            let isLearning = item.name.lowercased() == learning
            if item.name.hasSuffix("-wal") || item.name.hasSuffix("-journal") { continue }
            guard try isDatabase(file) else {
                if isLearning { throw Failure.database }
                continue
            }
            let db = try open(file, SQLITE_OPEN_READWRITE)
            defer { sqlite3_close(db) }
            try check(db, learning: isLearning)
            guard sqlite3_wal_checkpoint_v2(db, "main", SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK
            else { throw Failure.database }
            databases.insert(item.name)
        }
        for item in items where !item.directory && item.name.hasPrefix(home + "/") {
            for suffix in ["-wal", "-journal"] where item.name.hasSuffix(suffix) {
                guard databases.contains(String(item.name.dropLast(suffix.count))) else { throw Failure.database }
            }
        }
    }
}
