import XCTest
@testable import DshIOS

final class SessionHistoryPageTests: XCTestCase {
    private func reply(_ sequences: [Int], cursor: Int = 42, more: Bool = false) -> JSON {
        ["cursor": .number(Double(cursor)), "hasMore": .bool(more), "records": .array(sequences.map {
            ["event": ["type": "tool/result", "seq": .number(Double($0))]]
        })]
    }

    func testPinnedCutAndChronologicalRecords() {
        let page = SessionHistoryPage(reply([3, 8, 19], more: true), before: 20, through: 42)
        XCTAssertEqual(page?.events.map { $0["seq"].int ?? -1 }, [3, 8, 19])
        XCTAssertEqual(page?.hasMore, true)
        XCTAssertNil(SessionHistoryPage(reply([19], cursor: 43), before: 20, through: 42))
    }

    func testMalformedPagesCannotAdvanceOrMarkHistoryExhausted() {
        for invalid in [[8, 8], [9, 8], [8, 20], [-1, 19]] {
            XCTAssertNil(SessionHistoryPage(reply(invalid), before: 20, through: 42))
        }
        XCTAssertNil(SessionHistoryPage(reply([], more: true), before: 20, through: 42))
        XCTAssertEqual(SessionHistoryPage(reply([]), before: 0, through: 42)?.hasMore, false)
    }
}
