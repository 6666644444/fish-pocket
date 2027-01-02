import Foundation
import SQLite3
import XCTest
@testable import DshIOS

final class MigrationDatabaseTests: XCTestCase {
    private let fm = FileManager.default

    private func scratch() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func database(_ directory: URL, _ name: String, _ sql: String) throws -> OpaquePointer {
        let file = directory.appendingPathComponent(name)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK, let db,
              sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw FishArchive.Failure.invalid
        }
        return db
    }

    private let library = """
        PRAGMA application_id=0x4C524E31;
        CREATE TABLE notes(id INTEGER PRIMARY KEY, title TEXT, body TEXT);
        CREATE TABLE research_jobs(report TEXT);
        INSERT INTO notes VALUES(1,'title','body');
        INSERT INTO research_jobs VALUES('example');
        """

    func testAliasedContainerWithLiveWALCanPreviewRestoreAndUndo() throws {
        let dir = try scratch()
        let physical = dir.appendingPathComponent("private/var", isDirectory: true)
        let alias = dir.appendingPathComponent("var", isDirectory: true)
        try fm.createDirectory(at: physical, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: physical)
        let support = alias.appendingPathComponent("mobile/Containers/Data/Application/" + UUID().uuidString + "/Library/Application Support")
        let store = MigrationStore(data: support.appendingPathComponent("dsh-ios"))
        let old = support.appendingPathComponent("old")
        let zip = support.appendingPathComponent("old.zip")
        let db = try database(store.data, MigrationFiles.learning, "PRAGMA journal_mode=WAL;" + library)
        var closed = false
        defer { if !closed { sqlite3_close(db) } }
        XCTAssertTrue(fm.fileExists(atPath: store.data.appendingPathComponent(MigrationFiles.learning).path + "-wal"))
        let prior = try database(old, MigrationFiles.learning, library + "INSERT INTO notes VALUES(2,'older','text');")
        XCTAssertEqual(sqlite3_close(prior), SQLITE_OK)
        for path in ["bot/usage.sqlite", "bot/coordination.sqlite", "workspace/资料/memes.db"] {
            let sample = try database(old, FishArchive.home + "/" + path, "CREATE TABLE sample(id INTEGER);")
            XCTAssertEqual(sqlite3_close(sample), SQLITE_OK)
        }
        try FishArchive.pack(old, to: zip)
        let original = try Data(contentsOf: zip)
        let plan = try MigrationRestore.prepare(store: store, zip: zip)
        XCTAssertEqual(plan.incoming.notes, 2)
        XCTAssertEqual(plan.incoming.reports, 1)
        XCTAssertEqual(plan.current.notes, 1)
        XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
        try plan.stage(store: store, mode: .replace)
        try plan.schedule(store: store)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        closed = true
        XCTAssertEqual(store.coldStart(), .restored)
        XCTAssertEqual(try MigrationChats.inspect(store.data).summary.notes, 2)
        try store.scheduleUndo()
        XCTAssertEqual(store.coldStart(), .restored)
        XCTAssertEqual(try MigrationChats.inspect(store.data).summary.notes, 1)
        XCTAssertEqual(try Data(contentsOf: zip), original)
    }

    func testDesktopTrigramLibrarySurvivesValidationAndReexport() throws {
        // Synthetic Python sqlite3 + zipfile fixture, using the two FTS5 trigram
        // tables and triggers in engine/plugins/learning/store.mjs. The host
        // SQLite need not be built with the same tokenizers as the producer.
        let fixture = """
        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
        AAAA==
        """
        let dir = try scratch(), zip = dir.appendingPathComponent("fixture.zip")
        try XCTUnwrap(Data(base64Encoded: fixture, options: .ignoreUnknownCharacters)).write(to: zip)
        let unpacked = dir.appendingPathComponent("unpacked")
        try FishArchive.unpack(zip, into: unpacked)
        let second = dir.appendingPathComponent("round-trip.zip")
        try FishArchive.pack(unpacked, to: second)
        let check = dir.appendingPathComponent("checked")
        try FishArchive.unpack(second, into: check)
        for folder in [unpacked, check] {
            let counts = try MigrationChats.inspect(folder).summary
            XCTAssertEqual(counts.notes, 1)
            XCTAssertEqual(counts.reports, 1)
        }
    }

    func testFailedOpenKeepsExtendedCodeButNotUserPaths() throws {
        let dir = try scratch()
        let privateName = "private-session-name.db"
        XCTAssertThrowsError(try MigrationDatabase(privateName).open(in: dir, flags: SQLITE_OPEN_READONLY)) { error in
            let issue = error as? MigrationDatabase.Issue
            XCTAssertEqual(issue?.kind, .other)
            XCTAssertEqual(issue?.step, .open)
            XCTAssertEqual(issue?.code.map { $0 & 0xff }, SQLITE_CANTOPEN)
            XCTAssertFalse(issue?.diagnostic.contains(privateName) ?? true)
            XCTAssertFalse(issue?.diagnostic.contains(dir.path) ?? true)
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    func testOnlyContainerAncestorsMayBeAliases() throws {
        let base = try scratch()
        let root = base.appendingPathComponent("data", isDirectory: true)
        let db = try database(root, MigrationFiles.learning, library)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let folder = root.appendingPathComponent(MigrationFiles.learning).deletingLastPathComponent()
        let file = folder.appendingPathComponent("learning.db")
        let original = try Data(contentsOf: file)
        let link = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        let leaf = root.appendingPathComponent("leaf.sqlite")
        try fm.createSymbolicLink(at: leaf, withDestinationURL: file)
        for name in ["leaf.sqlite", "alias/learning.db", "../data/leaf.sqlite", "/tmp/db", "alias//db"] {
            XCTAssertThrowsError(try MigrationDatabase(name).open(in: root, flags: SQLITE_OPEN_READONLY))
        }
        for suffix in ["-wal", "-shm", "-journal"] {
            let sidecar = URL(fileURLWithPath: file.path + suffix)
            try fm.createSymbolicLink(at: sidecar, withDestinationURL: file)
            XCTAssertThrowsError(try MigrationDatabase(MigrationFiles.learning).open(in: root, flags: SQLITE_OPEN_READWRITE))
            try fm.removeItem(at: sidecar)
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testUnreadableDatabasePagesAndOrphanJournalsAbortWithoutActivation() throws {
        let dir = try scratch()
        let root = dir.appendingPathComponent("unpacked")
        let file = root.appendingPathComponent(MigrationFiles.learning)
        sqlite3_close(try database(root, MigrationFiles.learning, library))
        let original = try Data(contentsOf: file)
        // Retain the header and application ID but truncate table pages.
        try original.prefix(4096).write(to: file)
        XCTAssertThrowsError(try MigrationFiles.validate(root)) { error in
            let issue = error as? MigrationDatabase.Issue
            XCTAssertEqual(issue?.kind, .learning)
            XCTAssertNotNil(issue?.code)
        }
        try original.write(to: file)
        try Data([1]).write(to: file.deletingLastPathComponent().appendingPathComponent("orphan.db-wal"))
        XCTAssertThrowsError(try MigrationFiles.validate(root)) { error in
            XCTAssertEqual((error as? MigrationDatabase.Issue)?.step, .journal)
        }
        XCTAssertFalse(fm.fileExists(atPath: MigrationStore(data: root).marker.path))
    }

    func testIntactIncomingZIPAndBadLocalDatabaseAreDistinguished() throws {
        let base = try scratch()
        let store = MigrationStore(data: base.appendingPathComponent("data"))
        let old = base.appendingPathComponent("old")
        let zip = base.appendingPathComponent("backup.zip")
        sqlite3_close(try database(old, MigrationFiles.learning, library))
        try FishArchive.pack(old, to: zip)
        let bytes = try Data(contentsOf: zip)
        sqlite3_close(try database(store.data, MigrationFiles.learning, "CREATE TABLE unrelated(id INTEGER);"))
        XCTAssertThrowsError(try MigrationRestore.prepare(store: store, zip: zip)) { error in
            let issue = error as? MigrationDatabase.Issue
            XCTAssertEqual(issue?.scope, .rollback)
            XCTAssertEqual(issue?.step, .applicationID)
            XCTAssertEqual(issue?.kind, .learning)
        }
        XCTAssertEqual(try Data(contentsOf: zip), bytes)
        XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
        XCTAssertFalse(fm.fileExists(atPath: store.safetyZip.path))
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: base.path).contains { $0.hasPrefix("dsh-ios.preview-") })
    }

    func testBadIncomingLibraryBlocksBeforeLocalCopyEvenWithValidZIPChecksums() throws {
        let base = try scratch()
        let store = MigrationStore(data: base.appendingPathComponent("absent"))
        let old = base.appendingPathComponent("old")
        let zip = base.appendingPathComponent("backup.zip")
        let name = FishArchive.home + "/learning/ordinary.db"
        sqlite3_close(try database(old, name, "CREATE TABLE unrelated(id INTEGER);"))
        try FishArchive.pack(old, to: zip)
        // Change only the equal-length names in the two ZIP headers, not the file's CRC.
        var bytes = try Data(contentsOf: zip)
        for _ in 0..<2 {
            let range = try XCTUnwrap(bytes.range(of: Data(name.utf8)))
            bytes.replaceSubrange(range, with: Data(MigrationFiles.learning.utf8))
        }
        try bytes.write(to: zip)
        try FishArchive.unpack(zip)
        XCTAssertThrowsError(try MigrationRestore.prepare(store: store, zip: zip)) { error in
            let issue = error as? MigrationDatabase.Issue
            XCTAssertEqual(issue?.scope, .incoming)
            XCTAssertEqual(issue?.step, .applicationID)
            XCTAssertEqual(issue?.kind, .learning)
        }
        XCTAssertEqual(try Data(contentsOf: zip), bytes)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: base.path).sorted(), ["backup.zip", "old"])
    }
}
