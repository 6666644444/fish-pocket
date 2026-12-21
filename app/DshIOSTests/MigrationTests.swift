import SQLite3
import XCTest
@testable import DshIOS

final class MigrationTests: XCTestCase {
    private let fm = FileManager.default

    private func scratch() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func put(_ string: String, in root: URL, _ path: String) throws {
        let file = root.appendingPathComponent(path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(string.utf8).write(to: file)
    }

    private let chat = FishArchive.home + "/sessions/hello/session.jsonl"

    func testRoundTripIncludesWorkspaceWithoutCredentialsOrRecovery() throws {
        let dir = try scratch()
        let data = dir.appendingPathComponent("dsh-ios")
        let zip = dir.appendingPathComponent("backup.zip")
        let output = dir.appendingPathComponent("out")
        let included = [chat, "root/home/dsh/workspace/Cargo.lock", "root/home/dsh/workspace/资料 1.xlsx",
                        FishArchive.home + "/bot/state.json", FishArchive.home + "/skills/mine/SKILL.md", "drafts/1"]
        let privateFiles = ["root/home/dsh/.ictrl/token.json", "root/home/dsh/.ios/last-good/.credentials.yaml", "root/home/dsh/.ios/recovery-request.json",
                            FishArchive.home + "/profiles/web/cordis.patch.yml", FishArchive.home + "/bot/secrets.json.bak",
                            FishArchive.home + "/.credentials.yaml", "root/home/dsh/workspace/.env"]
        for path in included { try put("public value", in: data, path) }
        for path in privateFiles { try put("secret-marker", in: data, path) }
        try fm.createSymbolicLink(at: data.appendingPathComponent("link"), withDestinationURL: dir)
        try FishArchive.pack(data, to: zip)
        XCTAssertNil(try Data(contentsOf: zip).range(of: Data("secret-marker".utf8)))
        try FishArchive.unpack(zip, into: output)
        for path in included { XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(path)), Data("public value".utf8)) }
        for path in privateFiles + ["link"] { XCTAssertFalse(fm.fileExists(atPath: output.appendingPathComponent(path).path)) }
    }

    func testWALIsSnapshottedInIsolatedLearningDirectory() throws {
        let dir = try scratch(), data = dir.appendingPathComponent("data")
        let file = data.appendingPathComponent(MigrationFiles.learning)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = "PRAGMA journal_mode=WAL; PRAGMA application_id=0x4C524E31; CREATE TABLE books(id INTEGER); INSERT INTO books VALUES (42);"
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(fm.fileExists(atPath: file.path + "-wal"))
        let zip = dir.appendingPathComponent("db.zip"), out = dir.appendingPathComponent("out")
        try FishArchive.pack(data, to: zip)
        let before = try MigrationFiles.observed(data)
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM books", nil, nil, nil), SQLITE_OK)
        XCTAssertNotEqual(try MigrationFiles.observed(data), before)
        try FishArchive.unpack(zip, into: out)
        XCTAssertFalse(fm.fileExists(atPath: out.appendingPathComponent(FishArchive.home + "/learning.db").path))
        var restored: OpaquePointer?, statement: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(out.appendingPathComponent(MigrationFiles.learning).path, &restored, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement); sqlite3_close(restored) }
        XCTAssertEqual(sqlite3_prepare_v2(restored, "SELECT id FROM books", -1, &statement, nil), SQLITE_OK)
        guard sqlite3_step(statement) == SQLITE_ROW else { return XCTFail("missing snapshot") }
        XCTAssertEqual(sqlite3_column_int(statement, 0), 42)
    }

    // Independent fixtures made with Python zipfile, including raw DEFLATE.
    private let rescue = "UEsDBBQAAAAIAAAAIQCGphA2BwAAAAUAAAArAAAAZHNoLWlvcy9yb290L2hvbWUvZHNoLy5kc2gvc2Vzc2lvbnMvcmVzY3VlZMtIzcnJBwBQSwECFAMUAAAACAAAACEAhqYQNgcAAAAFAAAAKwAAAAAAAAAAAAAAgIEAAAAAZHNoLWlvcy9yb290L2hvbWUvZHNoLy5kc2gvc2Vzc2lvbnMvcmVzY3VlZFBLBQYAAAAAAQABAFkAAABQAAAAAAA="

    func testDesktopRescueAndRejectedZipEntries() throws {
        let dir = try scratch(), file = dir.appendingPathComponent("dsh-ios.zip")
        let out = dir.appendingPathComponent("out")
        for path in ["../a", "/a", "a\\b", "a//b", "C:/archive", "x/../\u{0301}a", "a/./b"] {
            XCTAssertThrowsError(try FishArchive.checkName(path))
        }
        for text in [
            "UEsDBBQAAAAIAAAAIQCGphA2BwAAAAUAAAAfAAAAcm9vdC9ob21lL2RzaC8uZHNoL3Nlc3Npb25zL2JhZMtIzcnJBwBQSwECFAMUAAAACAAAACEAhqYQNgcAAAAFAAAAHwAAAAAAAAAAAAAA/6EAAAAAcm9vdC9ob21lL2RzaC8uZHNoL3Nlc3Npb25zL2JhZFBLBQYAAAAAAQABAE0AAABEAAAAAAA=",
            "UEsDBBQAAAAIAAAAIQCGphA2BwAAAAUAAAAaAAAAcm9vdC9ob21lL2RzaC9taXNzaW5nL2RhdGHLSM3JyQcAUEsBAhQDFAAAAAgAAAAhAIamEDYHAAAABQAAABoAAAAAAAAAAAAAAICBAAAAAHJvb3QvaG9tZS9kc2gvbWlzc2luZy9kYXRhUEsFBgAAAAABAAEASAAAAD8AAAAAAA==",
            "UEsDBBQAAAAIAAAAIQCGphA2BwAAAAUAAAAlAAAAcm9vdC9ob21lL2RzaC8uZHNoLy4uLy4uLy4uLy4uLy4uL2JhZMtIzcnJBwBQSwECFAMUAAAACAAAACEAhqYQNgcAAAAFAAAAJQAAAAAAAAAAAAAAgIEAAAAAcm9vdC9ob21lL2RzaC8uZHNoLy4uLy4uLy4uLy4uLy4uL2JhZFBLBQYAAAAAAQABAFMAAABKAAAAAAA=",
            "UEsDBBQAAAAIAAAAIQAAAAAAAgAAAAAAAAATAAAAcm9vdC9ob21lL2RzaC8uZHNoLwMAUEsBAhQDFAAAAAgAAAAhAAAAAAACAAAAAAAAABMAAAAAAAAAAAAAAMBBAAAAAHJvb3QvaG9tZS9kc2gvLmRzaC9QSwUGAAAAAAEAAQBBAAAAMwAAAAAA"
        ] {
            try XCTUnwrap(Data(base64Encoded: text)).write(to: file)
            XCTAssertThrowsError(try FishArchive.unpack(file, into: out))
            XCTAssertFalse(fm.fileExists(atPath: out.path))
        }
        var contents = try XCTUnwrap(Data(base64Encoded: rescue))
        let original = contents
        let central = try XCTUnwrap(contents.range(of: Data([80, 75, 1, 2]))).lowerBound
        contents[central + 16] ^= 1
        contents[14] ^= 1
        try contents.write(to: file)
        XCTAssertThrowsError(try FishArchive.unpack(file, into: out))
        XCTAssertFalse(fm.fileExists(atPath: out.path))
        contents = original
        contents[central+27] = 255
        try contents.write(to: file)
        XCTAssertThrowsError(try FishArchive.unpack(file, into: out))
        try original.write(to: file)
        try FishArchive.unpack(file, into: out)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(FishArchive.home + "/sessions/rescued")), Data("hello".utf8))
    }

    func testColdOnlyActivationAndRollbackAtBothMoves() throws {
        for failure in [0, 1, 2, 3] {
            let store = MigrationStore(data: try scratch().appendingPathComponent("dsh-ios"))
            let id = UUID()
            XCTAssertEqual(store.coldStart(), .normal)
            try put("older", in: store.backup, chat)
            try put("original", in: store.data, chat)
            try put("replacement", in: store.staging(id), chat)
            try store.schedule(id)
            XCTAssertThrowsError(try store.schedule(id))
            XCTAssertEqual(try Data(contentsOf: store.data.appendingPathComponent(chat)), Data("original".utf8))
            if failure == 3 {
                // Simulate a killed process after the first rename.
                try fm.moveItem(at: store.backup, to: store.marker.deletingLastPathComponent().appendingPathComponent("dsh-ios.previous-" + id.uuidString))
                try fm.moveItem(at: store.data, to: store.backup)
            }
            let outcome = store.coldStart { if failure == $0 { throw FishArchive.Failure.invalid } }
            XCTAssertEqual(outcome, failure == 0 ? .restored : .rolledBack)
            XCTAssertEqual(try Data(contentsOf: store.data.appendingPathComponent(chat)), Data((failure == 0 ? "replacement" : "original").utf8))
            XCTAssertEqual(try Data(contentsOf: store.backup.appendingPathComponent(chat)), Data((failure == 0 ? "original" : "older").utf8))
            XCTAssertEqual(store.coldStart(), .normal)
        }
    }

    func testAutomaticRetentionAndRetryDoNotTouchOtherArchives() throws {
        let now = Date()
        XCTAssertFalse(BackupFolder.due(days: 0, success: nil, failed: nil, now: now))
        XCTAssertFalse(BackupFolder.due(days: 3, success: nil, failed: now.addingTimeInterval(-3599), now: now))
        XCTAssertFalse(BackupFolder.due(days: 3, success: now.addingTimeInterval(-86400), failed: nil, now: now))
        XCTAssertTrue(BackupFolder.due(days: 3, success: now.addingTimeInterval(-259200), failed: now.addingTimeInterval(-3600), now: now))
        let dir = try scratch(), zip = dir.appendingPathComponent("outside.zip")
        try XCTUnwrap(Data(base64Encoded: rescue)).write(to: zip)
        let manual = try BackupFolder.publish(zip, in: dir, automatic: false, history: [])
        XCTAssertTrue(manual.isEmpty)
        let keep = try fm.contentsOfDirectory(atPath: dir.path)
        var history = [String]()
        for _ in 1...4 {
            history = try BackupFolder.publish(zip, in: dir, automatic: true, history: history)
        }
        XCTAssertEqual(history.count, 3)
        try put("bad", in: dir, "broken")
        XCTAssertThrowsError(try BackupFolder.publish(dir.appendingPathComponent("broken"), in: dir, automatic: true, history: history))
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: dir.path)), Set(keep + history + ["broken"]))
    }

    func testBannerNeedsMatchingLiveBackgroundSuccessNoSystemOrIsland() throws {
        func event(_ n: Int, _ phase: String) -> TurnOutcome? {
            TurnOutcome(["turn": .number(Double(n)), "phase": .string(phase)])
        }
        var state = TurnBanner()
        func take(_ active: Bool = false, system: Bool = false, handled: Bool = false,
                  eligible: Bool = true, island: Bool = false) -> Int? {
            state.take("a", active: active, systemPending: system, systemHandled: handled, eligible: eligible, hasIsland: island)
        }
        for n in 1...10 {
            state.observe("a", event(n, "running"), live: n != 1, background: false)
            let end = n == 2 ? "cancelled" : n == 3 ? "failed" : "completed"
            state.observe("a", event(n, end), live: n != 4, background: n != 5)
            if n == 6 { state.foreground() }
            if n == 7 { XCTAssertNil(take(system: true)) }
            if n == 10 { XCTAssertNil(take(true)) }
            XCTAssertEqual(take(handled: n == 7, eligible: n != 8, island: n == 9), n == 10 ? n : nil)
            state.observe("a", event(n, "completed"), live: true, background: true)
            XCTAssertNil(take())
        }
    }
}
