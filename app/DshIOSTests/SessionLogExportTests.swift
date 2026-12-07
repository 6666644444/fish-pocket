import Foundation
import XCTest
@testable import DshIOS

final class SessionLogExportTests: XCTestCase {
    @MainActor
    func testTwoExportsOfTheSameSessionKeepTheirOwnDownloadedBytes() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let firstDownload = root.appending(path: "download-first")
        let secondDownload = root.appending(path: "download-second")
        try Data([1, 2]).write(to: firstDownload)
        try Data([3, 4]).write(to: secondDownload)
        let first = try SessionLogExportSheet.stageDownload(firstDownload, sessionId: "same-session", temporaryDirectory: root)
        let second = try SessionLogExportSheet.stageDownload(secondDownload, sessionId: "same-session", temporaryDirectory: root)

        XCTAssertEqual(first.lastPathComponent, second.lastPathComponent)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), Data([1, 2]))
        try files.removeItem(at: first.deletingLastPathComponent())
        XCTAssertEqual(try Data(contentsOf: second), Data([3, 4]))
    }
}
