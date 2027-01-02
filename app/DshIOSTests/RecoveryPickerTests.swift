import CryptoKit
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import DshIOS

final class RecoveryPickerTests: XCTestCase {
    @MainActor
    func testNativePickerDeliversExactlyOneURLPerPresentation() async throws {
        let url = URL(fileURLWithPath: "/tmp/first.zip")
        for kind in [RecoveryPicker.Kind.zip, .restoreFolder, .backupFolder] {
            var closes = 0
            let request = RecoveryPicker.Request(kind)
            let coordinator = RecoveryPicker.Coordinator(request: request) { closes += 1 }
            let picker = RecoveryPicker.makePicker(for: kind, delegate: coordinator)
            XCTAssertFalse(picker.allowsMultipleSelection)
            XCTAssertTrue(picker.delegate === coordinator)
            XCTAssertEqual(request.kind, kind)
            coordinator.documentPicker(picker, didPickDocumentsAt: [url])
            coordinator.documentPickerWasCancelled(picker)
            coordinator.documentPicker(picker, didPickDocumentsAt: [URL(fileURLWithPath: "/tmp/other.zip")])
            XCTAssertEqual(closes, 1)
            let result = try XCTUnwrap(request.result)
            XCTAssertEqual(try result.get(), url)
        }
    }

    @MainActor
    func testCancelEmptyAndAmbiguousSelectionsCannotStartAnImport() async throws {
        let request = RecoveryPicker.Request(.zip)
        var closes = 0
        let coordinator = RecoveryPicker.Coordinator(request: request) { closes += 1 }
        let picker = RecoveryPicker.makePicker(for: .zip, delegate: coordinator)
        coordinator.documentPickerWasCancelled(picker)
        let file = URL(fileURLWithPath: "/tmp/test.zip")
        coordinator.documentPicker(picker, didPickDocumentsAt: [file])
        XCTAssertNil(request.result)
        XCTAssertEqual(closes, 1)
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/test.zip"))
        for invalid in [[], [file, file], [remote]] {
            let next = RecoveryPicker.Request(.zip)
            XCTAssertTrue(next.finish(invalid))
            let result = try XCTUnwrap(next.result)
            XCTAssertThrowsError(try result.get())
        }
    }

    func testFolderCoordinatesTheMatchingFileWithoutSavingABookmarkOrRemovingIt() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("Import", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let input = folder.appendingPathComponent("备份.ZIP")
        let sample = Data(repeating: 81, count: FishArchive.blockSize + 53)
        try sample.write(to: input)
        let prior = UserDefaults.standard.data(forKey: "fish.backup.bookmark")
        for usingFolder in [true, false] {
            let target = dir.appendingPathComponent(UUID().uuidString)
            let receipt = try BackupFolder.read(usingFolder ? folder : input, fromFolder: usingFolder, to: target)
            XCTAssertEqual(receipt.name, input.lastPathComponent)
            XCTAssertEqual(receipt.fingerprint.bytes, sample.count)
            XCTAssertEqual(receipt.fingerprint.sha256, SHA256.hash(data: sample).map { String(format: "%02x", $0) }.joined())
            XCTAssertEqual(try Data(contentsOf: target), sample)
        }
        XCTAssertEqual(try Data(contentsOf: input), sample)
        XCTAssertEqual(UserDefaults.standard.data(forKey: "fish.backup.bookmark"), prior)
    }

    @MainActor
    func testPasteRequiresOneZIPAndCopiesBeforeProviderReturns() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let input = dir.appendingPathComponent("backup.zip")
        let output = dir.appendingPathComponent("preview.zip")
        let data = Data(repeating: 12, count: FishArchive.blockSize + 23)
        try data.write(to: input)
        let provider = NSItemProvider()
        provider.suggestedName = "backup.zip"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.zip.identifier, fileOptions: [], visibility: .all) { done in
            done(input, false, nil)
            return nil
        }
        XCTAssertThrowsError(try MigrationInput.pasted([]))
        XCTAssertThrowsError(try MigrationInput.pasted([NSItemProvider(object: input.path as NSString)]))
        XCTAssertThrowsError(try MigrationInput.pasted([provider, provider]))
        guard case .paste(let item) = try MigrationInput.pasted([provider]) else { return XCTFail("paste route") }
        let receipt = try await MigrationInput.receive(item, to: output)
        XCTAssertEqual(try Data(contentsOf: output), data)
        XCTAssertEqual(receipt.name, "backup.zip")
        XCTAssertNil(receipt.modified)
        XCTAssertEqual(receipt.fingerprint.bytes, data.count)
        XCTAssertEqual(receipt.fingerprint.sha256, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
}
