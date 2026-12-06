import XCTest
@testable import DshIOS

final class WorkspaceCheckpointTests: XCTestCase {
    func testCheckpointSurvivesSourceEditAndRejectsCorruptRecord() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("draft.bin")
        let record = root.appendingPathComponent("checkpoint.json")
        let original = Data([0, 255, 13, 10])
        let later = Data("later user edit".utf8)
        XCTAssertNil(try WorkspaceCheckpointDocument.load(record))
        try original.write(to: source)
        try WorkspaceCheckpointDocument.read(source).save(record)
        try later.write(to: source)
        let saved = try XCTUnwrap(WorkspaceCheckpointDocument.load(record))
        XCTAssertEqual(saved.name, "draft.bin")
        XCTAssertEqual(saved.bytes, original)
        XCTAssertEqual(try Data(contentsOf: source), later)

        var corrupt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
        corrupt["bytes"] = later.base64EncodedString()
        try JSONSerialization.data(withJSONObject: corrupt).write(to: record)
        XCTAssertThrowsError(try WorkspaceCheckpointDocument.load(record))

        try Data(repeating: 0, count: WorkspaceCheckpointDocument.limit + 1).write(to: source)
        XCTAssertThrowsError(try WorkspaceCheckpointDocument.read(source))
    }
}
