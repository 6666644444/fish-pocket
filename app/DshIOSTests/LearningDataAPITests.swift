import XCTest
@testable import DshIOS

/// Learning data management's wire format (Learning/DataViews.swift), against replies shaped
/// like engine/plugins/learning/portable.mjs sends. No engine runs here.
final class LearningDataAPITests: XCTestCase {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    func testDecodesSummaryAndDescribesWhatDeletionRemoves() throws {
        let reply = #"{"ok":true,"result":{"notebooks":2,"notes":5,"memories":3,"documents":1,"questions":7,"mistakes":2,"research":4}}"#
        let summary = try LearningAPI.decode(LearningDataSummary.self, data: data(reply), status: 200)
        XCTAssertEqual(summary.notes, 5)
        let text = LearningDataText.scope(summary)
        XCTAssertTrue(text.contains("5"))
        XCTAssertTrue(text.contains("7"))
        XCTAssertThrowsError(try summary.deletionRequest())
    }

    func testWholeLibraryDeletionUsesOnlyTheReviewedScope() throws {
        let reply = #"{"ok":true,"result":{"notebooks":2,"notes":5,"memories":3,"documents":1,"questions":7,"mistakes":2,"research":4,"flashcards":512,"paths":27,"visuals":33,"backups":18,"revision":"confirmed"}}"#
        var summary = try LearningAPI.decode(LearningDataSummary.self, data: data(reply), status: 200)
        let text = LearningDataText.scope(summary)
        for n in ["512", "27", "33", "18"] { XCTAssertTrue(text.contains(n)) }
        let params = try summary.deletionRequest()
        XCTAssertEqual(params["confirm"]?.string, "delete-learning-data")
        XCTAssertEqual(params["expectedRevision"]?.string, "confirmed")
        summary.backups = nil
        XCTAssertThrowsError(try summary.deletionRequest())
    }

    func testDecodesExportBackupsAndRestore() throws {
        let export = #"{"ok":true,"result":{"path":"/home/dsh/.dsh/learning/exports/learning-export-20261125-093000","notebooks":1,"notes":2,"memories":0,"documents":0,"questions":0,"research":1}}"#
        let exported = try LearningAPI.decode(LearningExport.self, data: data(export), status: 200)
        XCTAssertTrue(exported.path.hasPrefix("/home/dsh/.dsh/learning/exports/"))
        XCTAssertTrue(EnginePaths.real(exported.path).path.hasSuffix("learning/exports/learning-export-20261125-093000"))
        let list = #"{"ok":true,"result":[{"name":"learning-20261125-093000.db","bytes":167936}]}"#
        XCTAssertEqual(try LearningAPI.decode([LearningBackup].self, data: data(list), status: 200).first?.id, "learning-20261125-093000.db")
        let restored = #"{"ok":true,"result":{"restored":"learning-20261125-093000.db","schemaVersion":6,"previous":"learning-20261125-093100.db"}}"#
        XCTAssertEqual(try LearningAPI.decode(LearningRestored.self, data: data(restored), status: 200).schemaVersion, 6)
    }

    func testRestoreReceiptRequiresADistinctListedPreviousBackup() throws {
        let list = [LearningBackup(name: "selected.db", bytes: 1), LearningBackup(name: "old.db", bytes: 1)]
        let base = #"{"ok":true,"result":{"restored":"selected.db","schemaVersion":15"#
        for field in ["", #","previous":null"#, #","previous":"""#, #","previous":"selected.db""#] {
            let receipt = try LearningAPI.decode(LearningRestored.self, data: data(base + field + "}}"), status: 200)
            XCTAssertFalse(receipt.hasListedPrevious(in: list))
        }
        let receipt = LearningRestored(restored: "selected.db", schemaVersion: 15, previous: "old.db")
        XCTAssertFalse(receipt.hasListedPrevious(in: []))
        XCTAssertFalse(receipt.hasListedPrevious(in: [list[0]]))
        XCTAssertTrue(receipt.hasListedPrevious(in: list))
    }

    func testExportEvidenceReceiptMustMatchTheSelectedScope() throws {
        let base = #"{"path":"folder","notebooks":0,"notes":0,"memories":1,"documents":0,"questions":0,"research":0"#
        for field in ["", #","includesMemoryEvidence":false"#, #","includesMemoryEvidence":true"#] {
            let result = try JSONDecoder().decode(LearningExport.self, from: data(base + field + "}"))
            let included = field.hasSuffix("true")
            XCTAssertTrue(result.matchesSelection(includeMemoryEvidence: included))
            XCTAssertFalse(result.matchesSelection(includeMemoryEvidence: !included))
        }
        XCTAssertThrowsError(try JSONDecoder().decode(LearningExport.self, from: data(base + #","includesMemoryEvidence":"true"}"#)))
    }

    func testAnImportIntoAFullLibraryKeepsTheEngineMessage() {
        let reply = #"{"error":{"kind":"conflict","message":"the learning library is not empty"}}"#
        XCTAssertThrowsError(try LearningAPI.decode(JSON.self, data: data(reply), status: 409)) { error in
            XCTAssertEqual(error.localizedDescription, "the learning library is not empty")
        }
    }

    func testBackupsCarryTheirTimeAndKind() throws {
        let list = #"{"ok":true,"result":[{"name":"learning-2026-11-27-01-42-17-before-restore.db","bytes":1,"createdAt":1795714937000,"kind":"before-restore"},{"name":"learning-2026-11-27-01-40-00.db","bytes":2,"createdAt":1795714800000,"kind":"manual"}]}"#
        let backups = try LearningAPI.decode([LearningBackup].self, data: data(list), status: 200)
        XCTAssertEqual(backups.map(\.isBeforeRestore), [true, false])
        XCTAssertEqual(backups[0].date, Date(timeIntervalSince1970: 1_795_714_937))
    }

    func testDecodesTheLearningRecord() throws {
        let reply = #"{"ok":true,"result":[{"sessionId":"s1","mode":"socratic","endedAt":1795714937000,"updatedAt":1795714937000}]}"#
        let record = try LearningAPI.decode([LearningHistoryEntry].self, data: data(reply), status: 200)
        XCTAssertEqual(record.first?.mode, .socratic)
        XCTAssertEqual(record.first?.endedDate, Date(timeIntervalSince1970: 1_795_714_937))
    }

    func testTheLocalStampIsWhatTheEngineAccepts() {
        let stamp = LearningStamp.now()
        XCTAssertNotNil(stamp.range(of: #"^\d{4}-\d{2}-\d{2}-\d{2}-\d{2}-\d{2}$"#, options: .regularExpression), stamp)
    }
}
