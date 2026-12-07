import Foundation
import XCTest
@testable import DshIOS

final class ShareInboxTests: XCTestCase {
    @MainActor
    func testTwoSharesWaitInOrderAndAreConsumedOnce() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let target = "share-fixture"
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let composer = SessionModel(sessionId: target, app: app).composer
        composer.text = "Existing draft"

        for text in ["First share", "Second share"] {
            let id = UUID().uuidString
            let folder = root.appending(path: id, directoryHint: .isDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            app.enqueueShare(SharedDraft(id: id, text: text, files: [], folder: folder), for: target)
        }
        XCTAssertEqual(app.takeShares(for: "another-session").count, 0)
        let pending = app.takeShares(for: target)
        XCTAssertEqual(pending.compactMap(\.text), ["First share", "Second share"])
        XCTAssertTrue(app.takeShares(for: target).isEmpty)
        for share in pending { composer.addSharedDraft(share) }
        XCTAssertEqual(composer.text, "Existing draft\n\nFirst share\n\nSecond share")
        XCTAssertTrue(pending.allSatisfy { !files.fileExists(atPath: $0.folder.path) })
    }

    func testStreamedAttachmentMatchesTheDeclaredSizeAndLeavesNoPartialFile() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let source = root.appending(path: "source")
        let target = root.appending(path: "target")
        let payload = Data(repeating: 0xA7, count: 600_000) + Data([1, 2, 3])
        try payload.write(to: source)

        for observed in [payload.count - 1, payload.count + 1] {
            XCTAssertThrowsError(try ShareInbox.streamAttachment(from: source, to: target, expectedBytes: observed))
            XCTAssertFalse(files.fileExists(atPath: target.path))
        }
        try ShareInbox.streamAttachment(from: source, to: target, expectedBytes: payload.count)
        XCTAssertEqual(try Data(contentsOf: target), payload)
        XCTAssertThrowsError(try ShareInbox.streamAttachment(from: source, to: target, expectedBytes: 0))
        XCTAssertEqual(try Data(contentsOf: target), payload)
    }

    func testClaimKeepsAttachmentBytesAndRejectsInternalFilenames() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let inbox = root.appending(path: "inbox", directoryHint: .isDirectory)
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        let id = UUID().uuidString
        let delivery = inbox.appending(path: id, directoryHint: .isDirectory)
        try files.createDirectory(at: delivery, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let contents = Data([1, 2, 3])
        try contents.write(to: delivery.appending(path: "report.pdf"))
        try contents.write(to: inbox.appending(path: "outside.pdf"))
        try files.createSymbolicLink(at: delivery.appending(path: "link.pdf"), withDestinationURL: inbox.appending(path: "outside.pdf"))
        let manifest = ShareInbox.Delivery(target: .newConversation, text: "note",
                                           files: ["report.pdf", "delivery.json", "../outside.pdf", "link.pdf"], createdAt: .now)
        try JSONEncoder().encode(manifest).write(to: delivery.appending(path: "delivery.json"))

        XCTAssertFalse(ShareInbox.canUseAttachmentName("Delivery.JSON"))
        XCTAssertTrue(ShareInbox.canUseAttachmentName("Delivery 2.JSON"))
        XCTAssertNil(ShareInbox.take("..", from: inbox, into: staging))
        let taken = try XCTUnwrap(ShareInbox.take(id, from: inbox, into: staging))
        XCTAssertEqual(taken.target, .newConversation)
        XCTAssertEqual(taken.text, "note")
        XCTAssertEqual(taken.files.map(\.lastPathComponent), ["report.pdf"])
        XCTAssertNil(ShareInbox.take(id, from: inbox, into: staging))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(taken.files.first)), contents)
        try ShareInbox.returnDelivery(taken.id, from: taken.folder, into: inbox)
        let retried = try XCTUnwrap(ShareInbox.take(id, from: inbox, into: staging))
        XCTAssertNotEqual(retried.folder, taken.folder)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(retried.files.first)), contents)
    }

    func testRelaunchRecoversUnacknowledgedShareWithoutReplacingInboxEntry() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let inbox = root.appending(path: "inbox", directoryHint: .isDirectory)
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: root) }

        func write(_ id: String, text: String) throws {
            let folder = inbox.appending(path: id, directoryHint: .isDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appending(path: "note.txt"))
            let manifest = ShareInbox.Delivery(target: .session("target"), text: text, files: ["note.txt"], createdAt: .now)
            try JSONEncoder().encode(manifest).write(to: folder.appending(path: "delivery.json"))
        }

        let orphan = UUID().uuidString
        let collision = UUID().uuidString
        let consumed = UUID().uuidString
        try write(orphan, text: "恢复附件")
        try write(collision, text: "existing claim")
        try write(consumed, text: "already acknowledged")
        let claim = try XCTUnwrap(ShareInbox.take(orphan, from: inbox, into: staging))
        let older = try XCTUnwrap(ShareInbox.take(collision, from: inbox, into: staging))
        let done = try XCTUnwrap(ShareInbox.take(consumed, from: inbox, into: staging))
        try files.removeItem(at: done.folder)
        try write(collision, text: "new inbox entry")
        let unrelated = staging.appending(path: UUID().uuidString)
        try Data([7]).write(to: unrelated)
        XCTAssertNil(ShareInbox.take(orphan, from: inbox, into: staging))

        ShareInbox.recoverClaims(from: staging, into: inbox)
        ShareInbox.recoverClaims(from: staging, into: inbox)

        XCTAssertFalse(files.fileExists(atPath: claim.folder.path))
        XCTAssertTrue(files.fileExists(atPath: older.folder.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([7]))
        XCTAssertNil(ShareInbox.take(consumed, from: inbox, into: staging))
        let retried = try XCTUnwrap(ShareInbox.take(orphan, from: inbox, into: staging))
        XCTAssertEqual(retried.target, .session("target"))
        XCTAssertEqual(retried.text, "恢复附件")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(retried.files.first)), Data("恢复附件".utf8))
        XCTAssertEqual(ShareInbox.take(collision, from: inbox, into: staging)?.text, "new inbox entry")
    }
}
