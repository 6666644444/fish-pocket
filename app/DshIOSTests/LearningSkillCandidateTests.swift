import CryptoKit
import Foundation
import XCTest
@testable import DshIOS

final class LearningSkillCandidateTests: XCTestCase {
    private let encodedKey = String(repeating: "12", count: 32)

    func testCandidateAuthorityMatchesNodeFormat() {
        let fixture = Data("Firefly fixture".utf8)
        let tag = "68b67ac57609d3c11e5c27ea12aca342bd6f53aff52165c1c88e2501fe92db6c"
        XCTAssertTrue(LearningSkillCandidateAuthority.verifies(fixture, tag: tag, encodedKey: encodedKey))
        XCTAssertFalse(LearningSkillCandidateAuthority.verifies(fixture + Data([0]), tag: tag, encodedKey: encodedKey))
        XCTAssertFalse(LearningSkillCandidateAuthority.verifies(fixture, tag: tag, encodedKey: nil))
    }

    func testEngineBootstrapKeyCanAuthenticateNativeReview() throws {
        guard let encoded = LearningSkillCandidateAuthority.bootstrapKey(),
              let persisted = LearningSkillCandidateAuthority.currentKey else {
            return XCTFail("The app's skill review authority must be available from Keychain")
        }
        // Do not print Keychain material as part of an XCTest failure.
        XCTAssertTrue(encoded == persisted && encoded == LearningSkillCandidateAuthority.bootstrapKey(),
                      "Engine launch and native review must use the same persisted authority")
        let ascii = Array(encoded.utf8)
        guard ascii.count == 64 else { return XCTFail("Unexpected key encoding") }
        let bytes = stride(from: 0, to: ascii.count, by: 2).compactMap { index -> UInt8? in
            UInt8(String(decoding: ascii[index..<(index + 2)], as: UTF8.self), radix: 16)
        }
        guard bytes.count == 32 else { return XCTFail("Unexpected key encoding") }
        let payload = Data("skill candidate Keychain fixture".utf8)
        let tag = HMAC<SHA256>.authenticationCode(for: Data("firefly.skill-candidate.v2\0".utf8) + payload,
                                                   using: SymmetricKey(data: bytes))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(LearningSkillCandidateAuthority.verifies(payload, tag: tag, encodedKey: persisted))
        XCTAssertFalse(LearningSkillCandidateAuthority.verifies(payload + Data([0]), tag: tag, encodedKey: persisted))
    }

    private func sign(_ payload: Data) throws -> Data {
        let key = SymmetricKey(data: Data(repeating: 0x12, count: 32))
        let tag = HMAC<SHA256>.authenticationCode(for: Data("firefly.skill-candidate.v2\0".utf8) + payload,
                                                   using: key).map { String(format: "%02x", $0) }.joined()
        return try JSONSerialization.data(withJSONObject: ["version": 2, "payload": payload.base64EncodedString(), "tag": tag])
    }

    func testApprovalPublishesReviewedBytesWithoutReplacingExistingSkill() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let raw = try sign(Data(#"{"version":1,"skill":{"name":"reviewed-skill","description":"Review fixture","body":"保留实际预览内容"}}"#.utf8))
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        let proposal = root.appendingPathComponent(digest + ".json")
        let catalog = root.appendingPathComponent("skills", isDirectory: true)
        try raw.write(to: proposal)
        XCTAssertThrowsError(try LearningSkillCandidate.read(proposal, encodedKey: nil))
        let reviewed = try LearningSkillCandidate.read(proposal, encodedKey: encodedKey)
        XCTAssertTrue(reviewed.verifiedOrigin)
        XCTAssertFalse(manager.fileExists(atPath: catalog.path))
        try Data("{}".utf8).write(to: proposal)
        XCTAssertThrowsError(try LearningSkillCandidate.read(proposal, encodedKey: encodedKey))
        XCTAssertThrowsError(try reviewed.publish(into: catalog, source: proposal, encodedKey: encodedKey))
        try raw.write(to: proposal)
        try reviewed.publish(into: catalog, source: proposal, encodedKey: encodedKey)
        let output = catalog.appendingPathComponent("reviewed-skill/SKILL.md")
        XCTAssertEqual(try Data(contentsOf: output), Data(reviewed.preview.utf8))
        XCTAssertThrowsError(try reviewed.publish(into: catalog, source: proposal, encodedKey: encodedKey))
        XCTAssertEqual(try Data(contentsOf: output), Data(reviewed.preview.utf8))

        let restarted = try LearningSkillCandidate.read(proposal, encodedKey: encodedKey)
        XCTAssertTrue(restarted.canWithdraw(from: catalog, source: proposal))
        let attachment = output.deletingLastPathComponent().appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: attachment)
        let altered = Data("user edit".utf8)
        try altered.write(to: output)
        XCTAssertFalse(restarted.canWithdraw(from: catalog, source: proposal))
        XCTAssertThrowsError(try restarted.withdraw(from: catalog, source: proposal, encodedKey: encodedKey))
        XCTAssertEqual(try Data(contentsOf: output), altered)
        try Data(reviewed.preview.utf8).write(to: output)
        XCTAssertTrue(restarted.canWithdraw(from: catalog, source: proposal))
        try restarted.withdraw(from: catalog, source: proposal, encodedKey: encodedKey)
        XCTAssertFalse(manager.fileExists(atPath: output.path))
        XCTAssertTrue(manager.fileExists(atPath: attachment.path))
        XCTAssertEqual(try Data(contentsOf: proposal), raw)
        try manager.removeItem(at: attachment)
        try manager.removeItem(at: output.deletingLastPathComponent())
        try restarted.publish(into: catalog, source: proposal, encodedKey: encodedKey)
        let old = output.deletingLastPathComponent().appendingPathComponent("old-copy")
        try manager.moveItem(at: output, to: old)
        try Data(reviewed.preview.utf8).write(to: output)
        XCTAssertFalse(restarted.canWithdraw(from: catalog, source: proposal), "Matching bytes alone do not grant withdrawal")
        XCTAssertThrowsError(try restarted.withdraw(from: catalog, source: proposal, encodedKey: encodedKey))
        XCTAssertEqual(try Data(contentsOf: output), Data(reviewed.preview.utf8))
    }

    func testReviewRefusesLinkedCandidatesAndCaseEquivalentCatalogNames() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let raw = try sign(Data(#"{"version":1,"skill":{"name":"reviewed","description":"Fixture","body":"Steps"}}"#.utf8))
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        let proposal = root.appendingPathComponent(digest + ".json")
        let outside = root.appendingPathComponent("outside")
        try raw.write(to: outside)
        try files.createSymbolicLink(at: proposal, withDestinationURL: outside)
        XCTAssertThrowsError(try LearningSkillCandidate.read(proposal, encodedKey: encodedKey))
        try files.removeItem(at: proposal)
        try raw.write(to: proposal)
        let candidate = try LearningSkillCandidate.read(proposal, encodedKey: encodedKey)
        let catalog = root.appendingPathComponent("skills", isDirectory: true)
        try files.createDirectory(at: catalog, withIntermediateDirectories: false)
        let existing = catalog.appendingPathComponent("Reviewed.md")
        try Data("existing".utf8).write(to: existing)
        XCTAssertThrowsError(try candidate.publish(into: catalog, source: proposal, encodedKey: encodedKey))
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing".utf8))
    }

    func testUnsignedLegacyCandidateCanBeViewedButCannotBePublished() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let raw = Data(#"{"version":1,"skill":{"name":"legacy","description":"Fixture","body":"Previous draft"}}"#.utf8)
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        let proposal = root.appendingPathComponent(digest + ".json")
        try raw.write(to: proposal)
        let candidate = try LearningSkillCandidate.read(proposal, encodedKey: encodedKey)
        XCTAssertFalse(candidate.verifiedOrigin)
        XCTAssertTrue(candidate.preview.contains("Previous draft"))
        let catalog = root.appendingPathComponent("skills", isDirectory: true)
        XCTAssertThrowsError(try candidate.publish(into: catalog, source: proposal, encodedKey: encodedKey))
        XCTAssertFalse(files.fileExists(atPath: catalog.path))
    }
}
