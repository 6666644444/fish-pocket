import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// SQLite sees physical sandbox paths, not the engine's virtual /home tree.
/// Never resolve an archive-supplied component before asking SQLite for NOFOLLOW.
struct MigrationDatabase {
    enum Kind: String, Sendable { case learning, usage, coordination, memes, other }
    enum Step: String, Sendable {
        case path, open, settings, header, applicationID, check, snapshot, checkpoint, journal
    }
    enum Scope: Sendable { case incoming, rollback, merged, export }
    struct Issue: Error, Equatable {
        var scope: Scope = .export
        let kind: Kind
        let step: Step
        let code: Int32?

        // Do not expose paths, SQL, table names or sqlite3_errmsg from the archive.
        var diagnostic: String {
            ["SQLite", kind.rawValue, step.rawValue, code.map { String($0) }].compactMap { $0 }.joined(separator: " · ")
        }
    }

    static func during<T>(_ scope: Scope, _ work: () throws -> T) throws -> T {
        do { return try work() }
        catch var issue as Issue {
            issue.scope = scope
            throw issue
        }
    }

    private let name: String
    private let kind: Kind
    var isLearning: Bool { kind == .learning }

    init(_ name: String) {
        self.name = name
        switch name.lowercased() {
        case MigrationFiles.learning: kind = .learning
        case FishArchive.home + "/bot/usage.sqlite": kind = .usage
        case FishArchive.home + "/bot/coordination.sqlite": kind = .coordination
        case let path where path.hasSuffix("/memes.db"): kind = .memes
        default: kind = .other
        }
    }

    func issue(_ step: Step, db: OpaquePointer? = nil, status: Int32 = SQLITE_OK) -> Issue {
        let code = db.map { sqlite3_extended_errcode($0) } ?? SQLITE_OK
        let value = code == SQLITE_OK || code == SQLITE_ROW || code == SQLITE_DONE ? status : code
        return Issue(kind: kind, step: step, code: value == SQLITE_OK ? nil : value)
    }

    /// Foundation may shorten /private/var back to /var. A symlink even in
    /// a parent can trigger SQLITE_CANTOPEN_SYMLINK. Resolve only the trusted
    /// outer directory (above the engine root) and keep its raw POSIX spelling.
    private func path(in root: URL, relative: String) throws -> String {
        try FishArchive.checkName(relative)
        let fm = FileManager.default
        guard root.isFileURL,
              (try? fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType) == .typeDirectory
        else { throw issue(.path) }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = root.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return realpath(path, &buffer) != nil
        }
        guard resolved, let base = String(validatingUTF8: buffer), base.hasPrefix("/") else { throw issue(.path) }
        // Check each existing component without traversing a link. Split on
        // the actual slash byte, as in FishArchive.checkName.
        var parent = base
        for part in relative.utf8.split(separator: 0x2f).dropLast() {
            parent += "/" + String(decoding: part, as: UTF8.self)
            guard (try? fm.attributesOfItem(atPath: parent)[.type] as? FileAttributeType) == .typeDirectory
            else { throw issue(.path) }
        }
        let path = base + "/" + relative
        // SQLite can open these journal files implicitly. Reject even dangling
        // links. A new snapshot and absent sidecars need not exist yet.
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let step: Step = suffix.isEmpty ? .path : .journal
            let attributes: [FileAttributeKey: Any]
            do { attributes = try fm.attributesOfItem(atPath: path + suffix) }
            catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile { continue }
            catch { throw issue(step) }
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw issue(step) }
        }
        return path
    }

    func open(in root: URL, flags: Int32, temporaryName: String? = nil) throws -> OpaquePointer {
        let file = try path(in: root, relative: temporaryName ?? name)
        var db: OpaquePointer?
        let status = sqlite3_open_v2(file, &db, flags | SQLITE_OPEN_NOFOLLOW, nil)
        guard status == SQLITE_OK, let db else {
            let failure = issue(.open, db: db, status: status)
            sqlite3_close(db)
            throw failure
        }
        guard sqlite3_busy_timeout(db, 500) == SQLITE_OK,
              sqlite3_exec(db, "PRAGMA trusted_schema=OFF", nil, nil, nil) == SQLITE_OK else {
            let failure = issue(.settings, db: db)
            sqlite3_close(db)
            throw failure
        }
        return db
    }

    func check(_ db: OpaquePointer) throws {
        func scalar(_ query: String, _ step: Step) throws -> String {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW, let str = sqlite3_column_text(statement, 0)
            else { throw issue(step, db: db) }
            return String(cString: str)
        }
        if isLearning {
            guard try scalar("PRAGMA application_id", .applicationID) == String(0x4c524e31) else {
                throw issue(.applicationID)
            }
        }
        guard try scalar("PRAGMA quick_check(1)", .check) == "ok" else { throw issue(.check) }
    }
}
