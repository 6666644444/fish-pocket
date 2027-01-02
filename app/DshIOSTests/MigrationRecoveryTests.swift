import Foundation
import SQLite3
import XCTest
@testable import DshIOS

final class MigrationRecoveryTests: XCTestCase {
    private let fm = FileManager.default
    private let home = FishArchive.home + "/"

    private func scratch() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func put(_ root: URL, _ path: String, _ text: String) throws {
        let file = root.appendingPathComponent(path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func read(_ root: URL, _ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func chat(_ id: String) -> String {
        home + "sessions/project/" + id + "/session.v4.jsonl"
    }

    private func seed(_ root: URL, _ id: String) throws {
        try put(root, chat(id), "{\"type\":\"session\",\"version\":4,\"id\":\"\(id)\"}\n")
        try put(root, home + "bot/state.json", """
        {"version":1,"workspaceId":"\(id)-team","mainBotIds":["\(id)"],"bots":{"\(id)":{"id":"\(id)","name":"Fish","private":true,"instructions":"\(id)"}},"rooms":{},"revision":4,"plugins":{"marker":"\(id)"}}
        """)
        try put(root, home + "bot/memory/bots/\(id)/MEMORY.md", id)
        try put(root, home + "storages/workspace.json", """
        {"unit":{"name":"workspace","version":1},"global":{"initialized":true,"workspaceIds":["\(id)-team"],"archivedSessionIds":[],"pinnedSessionIds":[]},"tables":{"workspaces":{"\(id)-team":{"path":"/bot","sessionIds":["\(id)"]}}}}
        """)
        try put(root, "root/home/dsh/.dsh-fish/home.json", "{\"sessionId\":\"\(id)\"}")
        try put(root, home + "skills/\(id)/SKILL.md", id)
        try put(root, "root/home/dsh/.env", "must stay in the original directory")
    }

    func testLocalSnapshotFailureDoesNotBlameAnIntactIncomingArchive() throws {
        let base = try scratch()
        let store = MigrationStore(data: base.appendingPathComponent("fresh"))
        let old = base.appendingPathComponent("old")
        let zip = base.appendingPathComponent("copy.zip")
        try seed(old, "old")
        try FishArchive.pack(old, to: zip)
        let contents = try Data(contentsOf: zip)
        try fm.createDirectory(at: store.data.appendingPathComponent(FishArchive.home), withIntermediateDirectories: true)
        XCTAssertThrowsError(try MigrationRestore.prepare(store: store, zip: zip)) { error in
            XCTAssertEqual(error as? MigrationRestore.Issue, .localSnapshot)
        }
        XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
        XCTAssertEqual(try Data(contentsOf: zip), contents)
        try put(store.data, MigrationChats.spaces, "{}")
        let plan = try MigrationRestore.prepare(store: store, zip: zip)
        XCTAssertEqual(plan.current.sessions, 0)
        XCTAssertEqual(plan.incoming.sessions, 1)
        plan.discard(store: store)
        try put(base, "invalid.zip", "bad archive")
        XCTAssertThrowsError(try MigrationRestore.prepare(store: store, zip: base.appendingPathComponent("invalid.zip"))) {
            XCTAssertEqual($0 as? FishArchive.Failure, .invalid)
        }
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: base.path).contains { $0.hasPrefix("dsh-ios.preview-") })
    }

    func testUndoIsReversibleAndNeverConsumesThePreviousDirectoryOnAnInterruption() throws {
        for fault in [0, 1, 2, 3] {
            let store = MigrationStore(data: try scratch().appendingPathComponent("dsh-ios"))
            try seed(store.data, "new")
            try seed(store.backup, "old")
            XCTAssertTrue(store.canUndo)
            try store.scheduleUndo()
            XCTAssertThrowsError(try store.scheduleUndo())
            XCTAssertEqual(try read(store.data, home + "bot/memory/bots/new/MEMORY.md"), "new")
            let result = store.coldStart { if $0 == fault { throw FishArchive.Failure.invalid } }
            XCTAssertEqual(result, fault == 0 ? .restored : .rolledBack)
            if fault == 0 {
                XCTAssertTrue(fm.fileExists(atPath: store.data.appendingPathComponent(chat("old")).path))
                try store.scheduleUndo()
                XCTAssertEqual(store.coldStart(), .restored)
            }
            XCTAssertTrue(fm.fileExists(atPath: store.data.appendingPathComponent(chat("new")).path))
            XCTAssertTrue(fm.fileExists(atPath: store.backup.appendingPathComponent(chat("old")).path))
            XCTAssertEqual(store.coldStart(), .normal)
        }
    }

    func testPreviewIsReadOnlyAndBothMergeDirectionsKeepPrivateOwnershipAndTheSelectedBinding() throws {
        for useIncoming in [false, true] {
            let dir = try scratch(), old = dir.appendingPathComponent("old")
            let store = MigrationStore(data: dir.appendingPathComponent("dsh-ios"))
            let zip = dir.appendingPathComponent("source.zip")
            try seed(store.data, "new")
            try seed(old, "old")
            let grants = home + "heartbeat-data/settings/bindings.json"
            try put(old, grants, #"{"bindings":[{"sessionId":"old","observe":true}]}"#)
            try put(store.data, grants, #"{"bindings":[{"sessionId":"new","deliver":true}]}"#)
            try put(old, chat("same"), "{\"type\":\"session\",\"id\":\"same\",\"side\":\"old\"}\n")
            try put(store.data, chat("same"), "{\"type\":\"session\",\"id\":\"same\",\"side\":\"new\"}\n")
            try FishArchive.pack(old, to: zip)
            let plan = try MigrationRestore.prepare(store: store, zip: zip)
            XCTAssertEqual(plan.incoming.sessions, 2)
            XCTAssertEqual(plan.current.bots, 1)
            XCTAssertEqual(plan.commonSessions, 1)
            XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
            XCTAssertFalse(fm.fileExists(atPath: store.data.appendingPathComponent(chat("old")).path))
            try fm.removeItem(at: zip) // no second open or file substitution after preview
            try plan.stage(store: store, mode: useIncoming ? .backupFirst : .deviceFirst)
            try plan.schedule(store: store)
            XCTAssertEqual(store.coldStart(), .restored)
            if useIncoming {
                XCTAssertFalse(fm.fileExists(atPath: store.data.appendingPathComponent(grants).path))
            } else {
                XCTAssertTrue(try read(store.data, grants).contains("new"))
            }
            let winner = useIncoming ? "old" : "new"
            let donor = useIncoming ? "new" : "old"
            XCTAssertTrue(try read(store.data, chat("same")).contains(winner))
            XCTAssertTrue(try read(store.data, "root/home/dsh/.dsh-fish/home.json").contains(winner))
            XCTAssertFalse(fm.fileExists(atPath: store.data.appendingPathComponent(home + "skills/\(donor)/SKILL.md").path))
            let json = try JSONSerialization.jsonObject(with: Data(read(store.data, home + "bot/state.json").utf8)) as? [String: Any]
            let bots = try XCTUnwrap(json?["bots"] as? [String: [String: Any]])
            XCTAssertEqual(bots.count, 2)
            XCTAssertEqual((json?["plugins"] as? [String: String])?["marker"], winner)
            XCTAssertEqual((json?["mainBotIds"] as? [String])?.first, winner)
            for id in ["new", "old"] {
                XCTAssertEqual(bots[id]?["private"] as? Bool, true)
                XCTAssertEqual(try read(store.data, home + "bot/memory/bots/\(id)/MEMORY.md"), id)
                XCTAssertTrue(try read(store.data, chat(id)).contains(id))
            }
            let snapshot = dir.appendingPathComponent("snapshot")
            try FishArchive.unpack(store.safetyZip, into: snapshot)
            XCTAssertFalse(fm.fileExists(atPath: snapshot.appendingPathComponent("root/home/dsh/.env").path))
            XCTAssertTrue(try read(snapshot, chat("same")).contains("new"))
            XCTAssertFalse(fm.fileExists(atPath: snapshot.appendingPathComponent(chat("old")).path))
            try store.scheduleUndo()
            XCTAssertEqual(store.coldStart(), .restored)
            XCTAssertTrue(try read(store.data, "root/home/dsh/.env").contains("original"))
        }
    }

    func testMergingHistoryNeverEnablesDonorAutomationPermissionsOrPrivateMainRole() throws {
        let dir = try scratch(), other = dir.appendingPathComponent("other")
        let store = MigrationStore(data: dir.appendingPathComponent("current"))
        let zip = dir.appendingPathComponent("other.zip")
        try seed(store.data, "new")
        try seed(other, "old")
        try put(other, MigrationChats.team, """
        {"version":1,"mainBotIds":["old"],"bots":{"old":{"id":"old","name":"Fish","private":true,
        "instructions":"remember","permission":"unsafe","autoApprove":true,"workDir":"/tmp/other",
        "capabilities":["other"],"kickoff":{"main":true},"extraDirs":["/other"],"packs":["other"],
        "agentPreset":"other","hooks":["run"],"agents":["other"],"sectionId":"other"}},"rooms":{}}
        """)
        try FishArchive.pack(other, to: zip)
        let plan = try MigrationRestore.prepare(store: store, zip: zip)
        defer { plan.discard(store: store) }
        try plan.stage(store: store, mode: .deviceFirst)
        let stage = store.staging(plan.id)
        let team = try MigrationChats.object(stage, MigrationChats.team)
        let bots = try XCTUnwrap(team["bots"] as? RecoveryRoster.Table)
        let old = try XCTUnwrap(bots["old"])
        XCTAssertEqual(team["mainBotIds"] as? [String], ["new"])
        XCTAssertEqual(old["private"] as? Bool, true)
        XCTAssertEqual(old["instructions"] as? String, "remember")
        for key in ["permission", "autoApprove", "workDir", "extraDirs", "kickoff", "agentPreset",
                    "hooks", "agents", "sectionId"] { XCTAssertNil(old[key], key) }
        for key in ["packs", "capabilities"] { XCTAssertEqual(old[key] as? [String], [], key) }
        XCTAssertTrue(fm.fileExists(atPath: stage.appendingPathComponent(home + "bot/workspace").path))
    }

    func testClosedArchivesAndDetachedFishHistoriesCannotBecomeOrdinaryChats() throws {
        for kind in ["closed", "formerly-private"] {
            let dir = try scratch(), other = dir.appendingPathComponent("other")
            let store = MigrationStore(data: dir.appendingPathComponent("current"))
            let zip = dir.appendingPathComponent("other.zip")
            try seed(store.data, "new")
            try seed(other, "old")
            try put(other, chat("secret"), "{}\n")
            switch kind {
            case "closed":
                var team = try MigrationChats.object(other, MigrationChats.team)
                team["privateArchives"] = [["id": "deleted", "sessionIds": ["secret"]]]
                try MigrationChats.write(team, MigrationChats.team, to: other)
            default:
                try put(other, "bot-team.json", #"{"sessionIds":["old","secret"]}"#)
            }
            try FishArchive.pack(other, to: zip)
            let plan = try MigrationRestore.prepare(store: store, zip: zip)
            XCTAssertFalse(plan.canKeepDevice, kind)
            XCTAssertTrue(plan.canKeepBackup, kind)
            XCTAssertThrowsError(try plan.stage(store: store, mode: .deviceFirst))
            plan.discard(store: store)
            XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
        }
    }

    func testDetachedFishSessionStaysHiddenAcrossFutureExportsWithoutImportingItsBinding() throws {
        let dir = try scratch(), other = dir.appendingPathComponent("other")
        let store = MigrationStore(data: dir.appendingPathComponent("current"))
        let zip = dir.appendingPathComponent("other.zip")
        try seed(store.data, "new")
        try seed(other, "old")
        try put(other, chat("detached"), "{}\n")
        try put(other, "root/home/dsh/.dsh-fish/firefly-bot-binding.json",
                #"{"botId":"old","sessionId":"old","standaloneSessionId":"detached"}"#)
        try put(other, "fish-internal-sessions.json", #"{"sessionIds":["new"]}"#)
        try FishArchive.pack(other, to: zip)
        let plan = try MigrationRestore.prepare(store: store, zip: zip)
        defer { plan.discard(store: store) }
        XCTAssertTrue(plan.canKeepDevice)
        try plan.stage(store: store, mode: .deviceFirst)
        let stage = store.staging(plan.id)
        XCTAssertEqual(try RecoveryRoster.internalSessions(stage), ["detached"])
        XCTAssertFalse(fm.fileExists(atPath: stage.appendingPathComponent("root/home/dsh/.dsh-fish/firefly-bot-binding.json").path))
        let next = dir.appendingPathComponent("next.zip"), readBack = dir.appendingPathComponent("read")
        try FishArchive.pack(stage, to: next)
        try FishArchive.unpack(next, into: readBack)
        XCTAssertEqual(try RecoveryRoster.internalSessions(readBack), ["detached"])
        XCTAssertEqual(try read(readBack, chat("detached")), "{}\n")
    }

    func testRoomSessionsCannotMoveBetweenMembersWithTheSameGroupID() throws {
        let dir = try scratch(), other = dir.appendingPathComponent("other")
        let store = MigrationStore(data: dir.appendingPathComponent("current"))
        let zip = dir.appendingPathComponent("other.zip")
        for (root, owner) in [(store.data, "one"), (other, "two")] {
            try put(root, chat("shared"), "{}\n")
            try put(root, MigrationChats.team, """
            {"version":1,"bots":{"one":{"id":"one"},"two":{"id":"two"}},
             "rooms":{"r":{"id":"r","members":["one","two"],"sessions":{"\(owner)":"shared"}}}}
            """)
        }
        try FishArchive.pack(other, to: zip)
        let plan = try MigrationRestore.prepare(store: store, zip: zip)
        defer { plan.discard(store: store) }
        XCTAssertFalse(plan.canMerge)
        XCTAssertTrue(plan.supports(.replace))
    }

    func testChangedDataAndCancelledPreviewNeverPublishAnImport() throws {
        let dir = try scratch(), store = MigrationStore(data: dir.appendingPathComponent("dsh-ios"))
        try seed(store.data, "new")
        let zip = dir.appendingPathComponent("input.zip")
        try FishArchive.pack(store.data, to: zip)
        let plan = try MigrationRestore.prepare(store: store, zip: zip)
        try put(store.data, chat("later"), "another message")
        XCTAssertThrowsError(try plan.stage(store: store, mode: .replace))
        plan.discard(store: store)
        XCTAssertFalse(fm.fileExists(atPath: store.staging(plan.id).path))
        XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
        XCTAssertFalse(fm.fileExists(atPath: store.safetyZip.path))
        XCTAssertEqual(try read(store.data, chat("later")), "another message")
    }

    func testSameIDInTwoProjectsAndPrivateOwnerCollisionAreNeverMerged() throws {
        for duplicateProject in [true, false] {
            let dir = try scratch(), old = dir.appendingPathComponent("incoming")
            let store = MigrationStore(data: dir.appendingPathComponent("dsh-ios"))
            let zip = dir.appendingPathComponent("before.zip")
            try seed(store.data, "new")
            try seed(old, "old")
            if duplicateProject {
                try put(old, home + "sessions/another/old/session.v4.jsonl", "second")
            } else {
                // A public record with the same ID as a private Bot is not a match.
                try put(old, chat("new"), "public")
            }
            try FishArchive.pack(old, to: zip)
            let plan = try MigrationRestore.prepare(store: store, zip: zip)
            XCTAssertFalse(plan.canMerge)
            XCTAssertThrowsError(try plan.stage(store: store, mode: .deviceFirst))
            XCTAssertThrowsError(try plan.stage(store: store, mode: .backupFirst))
            XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
            plan.discard(store: store)
            XCTAssertFalse(fm.fileExists(atPath: store.preview(plan.id).path))
        }
    }

    func testPendingSwitchAndUndoCanBeCancelledBeforeColdStart() throws {
        let dir = try scratch(), old = dir.appendingPathComponent("incoming")
        let store = MigrationStore(data: dir.appendingPathComponent("dsh-ios"))
        let zip = dir.appendingPathComponent("old.zip")
        try seed(store.data, "new")
        try seed(old, "old")
        try FishArchive.pack(old, to: zip)
        for cancel in [true, false] {
            let plan = try MigrationRestore.prepare(store: store, zip: zip)
            try plan.stage(store: store, mode: .replace)
            try plan.schedule(store: store)
            XCTAssertThrowsError(try store.cancel(UUID()))
            plan.discard(store: store)
            XCTAssertTrue(fm.fileExists(atPath: store.staging(plan.id).path))
            if cancel {
                try store.cancel(plan.id)
                XCTAssertEqual(store.coldStart(), .normal)
                XCTAssertTrue(fm.fileExists(atPath: store.data.appendingPathComponent(chat("new")).path))
            } else {
                XCTAssertEqual(store.coldStart(), .restored)
                XCTAssertFalse(fm.fileExists(atPath: store.data.appendingPathComponent(chat("new")).path))
                let undo = try store.scheduleUndo()
                try store.cancel(undo)
                XCTAssertEqual(store.coldStart(), .normal)
                XCTAssertTrue(fm.fileExists(atPath: store.data.appendingPathComponent(chat("old")).path))
                XCTAssertTrue(store.canUndo)
            }
        }
    }

    func testPlanRefusesEditsAfterStagingAndKeepsPriorSnapshot() throws {
        let dir = try scratch(), store = MigrationStore(data: dir.appendingPathComponent("dsh-ios"))
        try seed(store.data, "new")
        try Data("safe".utf8).write(to: store.safetyZip)
        let zip = dir.appendingPathComponent("input.zip")
        try FishArchive.pack(store.data, to: zip)
        let plan = try MigrationRestore.prepare(store: store, zip: zip)
        try plan.stage(store: store, mode: .backupFirst)
        try put(store.data, chat("later"), "new")
        XCTAssertThrowsError(try plan.schedule(store: store))
        plan.discard(store: store)
        XCTAssertEqual(try Data(contentsOf: store.safetyZip), Data("safe".utf8))
        XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
        XCTAssertFalse(fm.fileExists(atPath: store.staging(plan.id).path))
    }

    func testWorkspaceOrdersAndIndependentLibrariesStaySeparate() throws {
        let dir = try scratch(), old = dir.appendingPathComponent("incoming")
        let store = MigrationStore(data: dir.appendingPathComponent("dsh-ios"))
        let zip = dir.appendingPathComponent("old.zip")
        try seed(store.data, "new")
        try seed(old, "old")
        func library(_ root: URL, rows: Int) throws {
            let file = root.appendingPathComponent(MigrationFiles.learning)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
            let sql = "PRAGMA application_id=0x4C524E31; CREATE TABLE notes(id INTEGER PRIMARY KEY); CREATE TABLE research_jobs(report TEXT);"
                + String(repeating: "INSERT INTO notes DEFAULT VALUES;", count: rows)
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        try library(store.data, rows: 1)
        try library(old, rows: 2)
        let workspace = home + "storages/workspace.json"
        let changed = try read(old, workspace).replacingOccurrences(of: "\"pinnedSessionIds\":[]", with: "\"pinnedSessionIds\":[\"old\"]")
        try put(old, workspace, changed)
        try FishArchive.pack(old, to: zip)
        let plan = try MigrationRestore.prepare(store: store, zip: zip)
        XCTAssertEqual(plan.current.notes, 1)
        XCTAssertEqual(plan.incoming.notes, 2)
        try plan.stage(store: store, mode: .deviceFirst)
        let stage = store.staging(plan.id)
        let registry = try MigrationChats.object(stage, workspace)
        let tables = try XCTUnwrap(registry["tables"] as? MigrationChats.Object)
        let records = try XCTUnwrap(tables["workspaces"] as? [String: MigrationChats.Object])
        let global = try XCTUnwrap(registry["global"] as? MigrationChats.Object)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records["new-team"]?["sessionIds"] as? [String], ["new", "old"])
        XCTAssertEqual(global["pinnedSessionIds"] as? [String], ["old"])
        let folder = stage.appendingPathComponent(home + "learning/backups")
        let databases = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "db" }
        XCTAssertEqual(databases.count, 1)
        XCTAssertEqual(try MigrationChats.inspect(stage).summary.notes, 1)
        let backup = try XCTUnwrap(databases.first)
        let check = dir.appendingPathComponent("library")
        let copied = check.appendingPathComponent(MigrationFiles.learning)
        try fm.createDirectory(at: copied.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: backup, to: copied)
        XCTAssertEqual(try MigrationChats.inspect(check).summary.notes, 2)
        plan.discard(store: store)
    }

    func testRestoredProfileFollowsSessionIDsOnlyAndDoesNotLeaveTheDevice() throws {
        let dir = try scratch(), old = dir.appendingPathComponent("incoming")
        let store = MigrationStore(data: dir.appendingPathComponent("dsh-ios"))
        let zip = dir.appendingPathComponent("old.zip")
        try seed(store.data, "new")
        try seed(old, "session-original")
        try put(old, home + "feiyu-mood/config.json", """
        {"slots":[{"id":"match","sessions":["original"]},{"id":"lost","sessions":["other"]},{"id":"mixed","sessions":["new","original"]}]}
        """)
        try put(old, "fish-restore-profile.json", "{\"id\":\"forged\"}")
        try FishArchive.pack(old, to: zip)
        let plan = try MigrationRestore.prepare(store: store, zip: zip)
        try plan.stage(store: store, mode: .backupFirst)
        try plan.schedule(store: store)
        XCTAssertEqual(store.coldStart(), .restored)
        let profile = try XCTUnwrap(RecoveryProfile.read(store.data))
        XCTAssertEqual(profile.moods, ["match": "session-original"])
        XCTAssertNotEqual(profile.key("test"), "test")
        let copy = dir.appendingPathComponent("copy.zip")
        let restored = dir.appendingPathComponent("unpacked")
        try FishArchive.pack(store.data, to: copy)
        try FishArchive.unpack(copy, into: restored)
        XCTAssertNil(RecoveryProfile.read(restored))
        let next = try MigrationRestore.prepare(store: store, zip: zip)
        try next.stage(store: store, mode: .deviceFirst)
        XCTAssertEqual(RecoveryProfile.read(store.staging(next.id))?.id, profile.id)
        next.discard(store: store)
        try store.scheduleUndo()
        XCTAssertEqual(store.coldStart(), .restored)
        XCTAssertNil(RecoveryProfile.read(store.data))
    }

    func testAmbiguousAndWorkspaceMoodSlotsNeverRebindByName() throws {
        let root = try scratch()
        try seed(root, "same")
        try put(root, home + "bot/state.json", """
        {"version":1,"bots":{"same":{"id":"same","name":"Fish"},"session-same":{"id":"session-same","name":"Fish"}}}
        """)
        try put(root, home + "feiyu-mood/config.json", """
        {"slots":[{"id":"slot","sessions":["same"],"label":"Fish"}]}
        """)
        XCTAssertTrue(RecoveryProfile.inferredMoods(root).isEmpty)
        try seed(root, "same")
        try put(root, home + "feiyu-mood/config.json", """
        {"模式":"workspace","slots":[{"id":"slot","sessions":["same"],"label":"Fish"}]}
        """)
        XCTAssertTrue(RecoveryProfile.inferredMoods(root).isEmpty)
    }
}
