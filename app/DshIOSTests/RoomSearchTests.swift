import Foundation
import XCTest
@testable import DshIOS

final class RoomSearchTests: XCTestCase {
    private let card = #"{"version":1,"fallback":"Visible 结论","root":{"type":"text","text":"hidden"}}"#

    @MainActor
    func testRedactsNeighborsAndRechecksVisibleTerms() throws {
        let raw = "~~~firefly-view\n" + card
        let hit: JSON = ["text": .string(raw), "seq": 3, "time": 10,
                         "before": ["text": .string(raw)], "after": ["text": "refusal"]]
        let page = RoomSearchHit.page(["results": .array([hit])], roomId: "room", terms: ["结论", "visible"],
                                      cursor: .init(), excluding: { $0["text"].string == "refusal" })
        let value = try XCTUnwrap(page.hits.first)
        XCTAssertEqual(value.id, "room:3")
        XCTAssertEqual(value.text, "Visible 结论")
        XCTAssertEqual(value.before?.text, value.text)
        XCTAssertNil(value.after)
        XCTAssertNil(page.next)
        XCTAssertEqual(RoomInfo(json: ["preview": .string("作者：" + raw)]).preview, "作者：Visible 结论")
        let note = "团队：作者：[A long message：1] " + raw
        XCTAssertEqual(RoomInfo(json: ["preview": .string(note)]).preview, "团队：作者：Visible 结论")
        XCTAssertTrue(RoomSearchHit.page(["results": .array([hit])], roomId: "room", terms: ["hidden"],
                                         cursor: .init(), excluding: { _ in false }).hits.isEmpty)
        XCTAssertTrue(RoomSearchHit.page(["results": .array([hit])], roomId: "room", terms: ["结论"],
                                         cursor: .init(), excluding: { _ in true }).hits.isEmpty)
    }

    @MainActor
    func testFilteredPageStillAdvancesRawCursorAndMasksDecodedToken() throws {
        let raw = "~~~firefly-view\n" + card + "\n~~~"
        let records: [JSON] = (1...20).reversed().map { ["seq": .number(Double($0)), "text": .string(raw)] }
        let page = RoomSearchHit.page(["results": .array(records), "hasMore": true], roomId: "room",
                                      terms: ["hidden"], cursor: .init(), excluding: { _ in false })
        XCTAssertTrue(page.hits.isEmpty)
        let next = try XCTUnwrap(page.next)
        XCTAssertEqual(next.before, 1)
        XCTAssertEqual(next.offset, 20)
        let partial = RoomSearchHit.page(["results": [["text": "hidden visible"]], "hasMore": true],
                                         roomId: "room", terms: ["hidden"], cursor: next, excluding: { _ in false })
        XCTAssertEqual(partial.hits.first?.text, "hidden visible")
        XCTAssertEqual(partial.next?.offset, 21)
        XCTAssertNil(partial.next?.before)
        let escaped = raw.replacingOccurrences(of: "Visible", with: #"sk-1234567890\u0061bcdefghijklm"#)
        let message = SecretMask.readableMessage(escaped)
        XCTAssertTrue(message.contains("结论"))
        XCTAssertFalse(message.contains("abcdefghijklm"))
        XCTAssertEqual(RoomSearchHit.terms("A a  b C d e f g h i j"), ["a","b","c","d","e","f","g","h"])
    }
}
