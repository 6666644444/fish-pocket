import Foundation
import SQLite3

/// Merge independent histories by their durable ID. A session is an append-only
/// event log with an internal sequence and cross-event references. Never join
/// two tails, rename an ID, or import a projection cache in place of the log.
struct MigrationChats {
    typealias Object = [String: Any]
    typealias Issue = MigrationRestore.Issue
    typealias Failure = FishArchive.Failure
    static let home = FishArchive.home + "/"
    static let team = home + "bot/state.json"
    static let spaces = home + "storages/workspace.json"
    static let fm = FileManager.default
    struct Summary: Sendable {
        let sessions: Int
        let bots: Int
        let rooms: Int
        let files: Int
        let bytes: Int
        let notes: Int?
        let reports: Int?
    }

    let summary: Summary
    let ids: Set<String>
    let botIDs: Set<String>
    let mergeable: Bool
    let files: [MigrationFiles.Source]
    let logs: [String: String]
    let roster: Object

    static func object(_ root: URL, _ path: String) throws -> Object {
        let file = root.appendingPathComponent(path)
        guard fm.fileExists(atPath: file.path) else { return [:] }
        let attr = try fm.attributesOfItem(atPath: file.path)
        guard attr[.type] as? FileAttributeType == .typeRegular,
              let size = attr[.size] as? NSNumber, size.intValue <= 16 * 1024 * 1024,
              let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object
        else { throw Issue.incompatible }
        return json
    }

    static func write(_ object: Object, _ path: String, to root: URL) throws {
        let file = root.appendingPathComponent(path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard bytes.count <= 16 * 1024 * 1024 else { throw Failure.limit }
        try bytes.write(to: file, options: .atomic)
    }

    static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && ![".", "..", "__proto__", "constructor", "prototype"].contains(value)
            && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    private static func learningCounts(_ root: URL) -> (Int?, Int?) {
        let dbURL = root.appendingPathComponent(MigrationFiles.learning)
        guard fm.fileExists(atPath: dbURL.path) else { return (0, 0) }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let url = dbURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(dbURL.lastPathComponent)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              sqlite3_exec(db, "PRAGMA trusted_schema=OFF", nil, nil, nil) == SQLITE_OK else { return (nil, nil) }
        func count(_ sql: String) -> Int? {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return Int(sqlite3_column_int64(statement, 0))
        }
        return (count("SELECT count(*) FROM notes"), count("SELECT count(*) FROM research_jobs WHERE length(report)>0"))
    }

    static func inspect(_ root: URL) throws -> Self {
        let files = try MigrationFiles.inventory(root, importing: true).filter { !$0.directory }
        let prefix = home + "sessions/"
        var byID: [String: String] = [:]
        var logs: [String: String] = [:]
        var ok = true
        for item in files where item.name.hasPrefix(prefix) {
            let parts = item.name.dropFirst(prefix.count).split(separator: "/").map(String.init)
            guard let name = parts.last,
                  name.hasSuffix(".jsonl.zstd") || name.hasSuffix(".jsonl") else { continue }
            guard parts.count == 3, identifier(parts[1]), item.bytes > 0,
                  name.range(of: #"^session(\.v[0-9]+)?\.jsonl(\.zstd)?$"#, options: .regularExpression) != nil
            else { ok = false; continue }
            let id = parts[1], project = parts[0]
            if let previous = byID[id], previous != project { ok = false }
            byID[id] = project
            logs[item.name] = id
        }
        let state = try? object(root, team)
        let bots = state?["bots"] as? [String: Object]
        let rooms = state?["rooms"] as? [String: Object]
        let ids = Set(byID.keys)
        let botIDs = Set((bots ?? [:]).keys)
        if state == nil || (state?.isEmpty == false &&
            (state?["version"] as? Int != 1 || bots == nil || rooms == nil)) { ok = false }
        if Set(ids.map { $0.lowercased() }).count != ids.count { ok = false }
        let counts = learningCounts(root)
        return Self(summary: Summary(sessions: ids.count, bots: botIDs.count, rooms: rooms?.count ?? 0,
                                     files: files.count, bytes: files.reduce(0) { $0 + $1.bytes },
                                     notes: counts.0, reports: counts.1),
                    ids: ids, botIDs: botIDs, mergeable: ok, files: files, logs: logs, roster: state ?? [:])
    }

    private static func copy(_ name: String, as path: String, from source: URL, to target: URL) throws {
        try Task.checkCancellation()
        try FishArchive.checkName(path)
        let file = source.appendingPathComponent(name)
        let dest = target.appendingPathComponent(path)
        guard MigrationFiles.include(path, directory: false, importing: true),
              try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular,
              !fm.fileExists(atPath: dest.path) else { throw Issue.conflict }
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: file, to: dest)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
    }

    /// Both directories came exclusively from FishArchive.unpack. Import only
    /// chat data, never the secondary profile, plugins, jobs, hooks or secrets.
    static func merge(from source: URL, into target: URL) throws {
        let primary = try inspect(target), donor = try inspect(source)
        guard primary.mergeable, donor.mergeable else { throw Issue.incompatible }
        let all = primary.ids.union(donor.ids)
        guard all.count == Set(all.map { $0.lowercased() }).count else { throw Issue.conflict }
        let fresh = donor.ids.subtracting(primary.ids)
        let addedBots = try RecoveryRoster.merge(primary: primary, donor: donor, from: source, into: target)
        var available = FishArchive.byteLimit - primary.summary.bytes
        let existing = Set(primary.files.map(\.name))
        for item in donor.files {
            let name = item.name
            let parts = name.split(separator: "/").map(String.init)
            let memory = name.hasPrefix(home + "bot/memory/bots/") && parts.count >= 9 &&
                addedBots.contains(parts[7]) && (name.hasSuffix(".md") || name.hasSuffix(".jsonl"))
            let note = name.hasPrefix(home + "bot/segment-notes/") && parts.count == 7 &&
                name.hasSuffix(".md") && fresh.contains(String((parts.last ?? "").dropLast(3)))
            let attachment = name.hasPrefix(home + "attachments/v1/objects/") && parts.count == 9 &&
                parts[7].count == 2 && parts[8].count == 64 && parts[8].hasPrefix(parts[7]) &&
                parts[8].utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            let history = donor.logs[name].map { fresh.contains($0) } ?? false
            guard history || memory || note || attachment else { continue }
            if existing.contains(name) {
                if attachment && fm.contentsEqual(atPath: source.appendingPathComponent(name).path,
                                                  andPath: target.appendingPathComponent(name).path) { continue }
                throw Issue.conflict
            }
            guard item.bytes <= available else { throw Failure.limit }
            available -= item.bytes
            try copy(name, as: name, from: source, to: target)
        }
        // Libraries contain independently allocated integer IDs. Keep the
        // other library as a validated, restorable database, never mix rows.
        if donor.files.contains(where: { $0.name == MigrationFiles.learning }) {
            let destination: String
            if existing.contains(MigrationFiles.learning) {
                if fm.contentsEqual(atPath: source.appendingPathComponent(MigrationFiles.learning).path,
                                    andPath: target.appendingPathComponent(MigrationFiles.learning).path) { return }
                let date = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
                destination = home + "learning/backups/learning-" + date + "-merge-" + UUID().uuidString + ".db"
            } else { destination = MigrationFiles.learning }
            try copy(MigrationFiles.learning, as: destination, from: source, to: target)
        }
    }
}
