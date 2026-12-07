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

        let restarted = try LearningSkillCandidate.read(proposal)
        XCTAssertTrue(restarted.canWithdraw(from: catalog, source: proposal))
        let attachment = output.deletingLastPathComponent().appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: attachment)
        let altered = Data("user edit".utf8)
        try altered.write(to: output)
        XCTAssertFalse(restarted.canWithdraw(from: catalog, source: proposal))
        XCTAssertThrowsError(try restarted.withdraw(from: catalog, source: proposal))
        XCTAssertEqual(try Data(contentsOf: output), altered)
        try Data(reviewed.preview.utf8).write(to: output)
        XCTAssertTrue(restarted.canWithdraw(from: catalog, source: proposal))
        try restarted.withdraw(from: catalog, source: proposal)
        XCTAssertFalse(manager.fileExists(atPath: output.path))
        XCTAssertTrue(manager.fileExists(atPath: attachment.path))
        XCTAssertEqual(try Data(contentsOf: proposal), raw)
        try manager.removeItem(at: attachment)
        try manager.removeItem(at: output.deletingLastPathComponent())
        try restarted.publish(into: catalog, source: proposal)
        let old = output.deletingLastPathComponent().appendingPathComponent("old-copy")
        try manager.moveItem(at: output, to: old)
        try Data(reviewed.preview.utf8).write(to: output)
        XCTAssertFalse(restarted.canWithdraw(from: catalog, source: proposal), "Matching bytes alone do not grant withdrawal")
        XCTAssertThrowsError(try restarted.withdraw(from: catalog, source: proposal))
        XCTAssertEqual(try Data(contentsOf: output), Data(reviewed.preview.utf8))
    }

    func testReviewRefusesLinkedCandidatesAndCaseEquivalentCatalogNames() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let raw = Data(#"{"version":1,"skill":{"name":"reviewed","description":"Fixture","body":"Steps"}}"#.utf8)
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        let proposal = root.appendingPathComponent(digest + ".json")
        let outside = root.appendingPathComponent("outside")
        try raw.write(to: outside)
        try files.createSymbolicLink(at: proposal, withDestinationURL: outside)
        XCTAssertThrowsError(try LearningSkillCandidate.read(proposal))
        try files.removeItem(at: proposal)
        try raw.write(to: proposal)
        let candidate = try LearningSkillCandidate.read(proposal)
        let catalog = root.appendingPathComponent("skills", isDirectory: true)
        try files.createDirectory(at: catalog, withIntermediateDirectories: false)
        let existing = catalog.appendingPathComponent("Reviewed.md")
        try Data("existing".utf8).write(to: existing)
        XCTAssertThrowsError(try candidate.publish(into: catalog, source: proposal))
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing".utf8))
    }
}
