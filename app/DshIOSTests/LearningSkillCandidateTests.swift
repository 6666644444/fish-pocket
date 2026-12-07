import CryptoKit
import Foundation
import XCTest
@testable import DshIOS

final class LearningSkillCandidateTests: XCTestCase {
    func testApprovalPublishesReviewedBytesWithoutReplacingExistingSkill() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let raw = Data(#"{"version":1,"skill":{"name":"reviewed-skill","description":"Review fixture","body":"保留实际预览内容"}}"#.utf8)
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        let proposal = root.appendingPathComponent(digest + ".json")
        let catalog = root.appendingPathComponent("skills", isDirectory: true)
        try raw.write(to: proposal)
        let reviewed = try LearningSkillCandidate.read(proposal)
        XCTAssertFalse(manager.fileExists(atPath: catalog.path))
        try Data("{}".utf8).write(to: proposal)
        XCTAssertThrowsError(try LearningSkillCandidate.read(proposal))
        XCTAssertThrowsError(try reviewed.publish(into: catalog, source: proposal))
        try raw.write(to: proposal)
        try reviewed.publish(into: catalog, source: proposal)
        let output = catalog.appendingPathComponent("reviewed-skill/SKILL.md")
        XCTAssertEqual(try Data(contentsOf: output), Data(reviewed.preview.utf8))
        XCTAssertThrowsError(try reviewed.publish(into: catalog, source: proposal))
        XCTAssertEqual(try Data(contentsOf: output), Data(reviewed.preview.utf8))
    }
}
