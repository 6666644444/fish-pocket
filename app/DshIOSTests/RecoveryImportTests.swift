import Foundation
import XCTest
@testable import DshIOS

final class RecoveryImportTests: XCTestCase {
    private let fm = FileManager.default

    private func folder() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testSingleZIPUsesOnlyVisibleDirectChildrenAndNeverGuesses() throws {
        let dir = try folder()
        let sub = dir.appendingPathComponent("unzipped", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: false)
        for name in ["unzipped/nested.zip", "._metadata.zip", "backup.zip.tmp", "notes.json"] {
            try Data("ignore".utf8).write(to: dir.appendingPathComponent(name))
        }
        XCTAssertThrowsError(try RecoveryImport.singleZIP(in: dir)) {
            XCTAssertEqual($0 as? RecoveryImport.Issue, .missing)
        }
        let input = dir.appendingPathComponent("手动 01.ZiP")
        try Data("original".utf8).write(to: input)
        XCTAssertEqual(try RecoveryImport.singleZIP(in: dir).lastPathComponent, input.lastPathComponent)
        try Data("second".utf8).write(to: dir.appendingPathComponent("second.zip"))
        XCTAssertThrowsError(try RecoveryImport.singleZIP(in: dir)) {
            XCTAssertEqual($0 as? RecoveryImport.Issue, .multiple)
        }
        XCTAssertEqual(try Data(contentsOf: input), Data("original".utf8))
    }

    func testFolderRejectsLinkAndDirectoryMasqueradingAsZIP() throws {
        let dir = try folder(), other = try folder()
        let archive = other.appendingPathComponent("other.zip")
        let link = dir.appendingPathComponent("shortcut.zip")
        try Data("not selected".utf8).write(to: archive)
        try fm.createSymbolicLink(at: link, withDestinationURL: archive)
        XCTAssertThrowsError(try RecoveryImport.singleZIP(in: dir))
        XCTAssertThrowsError(try RecoveryImport.copy(link, to: dir.appendingPathComponent("out")))
        try fm.removeItem(at: link)
        try fm.createDirectory(at: link, withIntermediateDirectories: false)
        XCTAssertThrowsError(try RecoveryImport.singleZIP(in: dir))
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("out").path))
    }

    func testCopyChecksCancellationAndDoesNotOverwrite() throws {
        let dir = try folder()
        let source = dir.appendingPathComponent("backup.zip")
        let dest = dir.appendingPathComponent("other.zip")
        let bytes = Data(repeating: 42, count: FishArchive.blockSize * 2 + 7)
        try bytes.write(to: source)
        try Data("keep".utf8).write(to: dest)
        XCTAssertThrowsError(try RecoveryImport.copy(source, to: dest))
        XCTAssertEqual(try Data(contentsOf: dest), Data("keep".utf8))
        let partial = dir.appendingPathComponent("cancelled.zip")
        var count = 0
        XCTAssertThrowsError(try RecoveryImport.copy(source, to: partial) {
            count += 1
            if count == 2 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(fm.fileExists(atPath: partial.path))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testFolderPreviewChecksOriginalArchiveBeforeAnyActivation() throws {
        let dir = try folder(), root = try folder()
        let store = MigrationStore(data: root.appendingPathComponent("new"))
        let old = root.appendingPathComponent("old")
        for target in [store.data, old] {
            let file = target.appendingPathComponent(MigrationChats.spaces)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: file)
        }
        let chat = old.appendingPathComponent(FishArchive.home + "/sessions/old/chat/session.v4.jsonl")
        try fm.createDirectory(at: chat.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"type\":\"session\",\"id\":\"chat\"}\n".utf8).write(to: chat)
        let source = dir.appendingPathComponent("old.zip")
        try FishArchive.pack(old, to: source)
        let original = try Data(contentsOf: source)
        let copy = root.appendingPathComponent("local.zip")
        try RecoveryImport.copy(RecoveryImport.singleZIP(in: dir), to: copy)
        let plan = try MigrationRestore.prepare(store: store, zip: copy)
        XCTAssertEqual(plan.current.sessions, 0)
        XCTAssertEqual(plan.incoming.sessions, 1)
        XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
        plan.discard(store: store)
        XCTAssertFalse(fm.fileExists(atPath: store.preview(plan.id).path))
        XCTAssertEqual(try Data(contentsOf: source), original)
        try Data("bad ZIP".utf8).write(to: copy)
        XCTAssertThrowsError(try MigrationRestore.prepare(store: store, zip: copy))
        XCTAssertFalse(fm.fileExists(atPath: store.marker.path))
    }
}
