import XCTest
@testable import DshIOS

final class ChatMoodSnapshotTests: XCTestCase {
    private func snapshot(_ binding: String, key: String = "mood-a") throws -> ChatMoodSnapshot {
        let json = """
        {
          "ok": true, "key": "\(key)", "mood": 72, "moodLabel": "开心", "emoji": "😊",
          "slots": [{"id": "mood-a", \(binding)}, {"id": "mood-b", "bot": "bot-b", "sessions": ["other"]}],
          "dims": [{"key": "happy", "label": "开心", "value": 20}],
          "lastReason": "聊起了喜欢的书",
          "timeline": [{"at": 1795714937000, "mood": 72, "reason": "聊起了喜欢的书"}]
        }
        """
        return try JSONDecoder().decode(ChatMoodSnapshot.self, from: Data(json.utf8))
    }

    func testReadsThePluginStateAndFollowsABotToANewPart() throws {
        let state = try snapshot(#""bot":"bot-a", "sessions":["old-part"]"#)
        XCTAssertEqual(state.mood, 72)
        XCTAssertEqual(state.dims.first?.value, 20)
        XCTAssertEqual(state.timeline?.first?.date, Date(timeIntervalSince1970: 1_795_714_937))
        XCTAssertTrue(state.belongs(to: "new-part", botID: "bot-a"))
        XCTAssertFalse(state.belongs(to: "old-part", botID: "bot-b"))
    }

    func testReadsAnOlderBindingBySession() throws {
        let state = try snapshot(#""sessions":["session-old-part"]"#)
        XCTAssertTrue(state.belongs(to: "old-part", botID: "bot-a"))
        XCTAssertFalse(state.belongs(to: "new-part", botID: "bot-a"))
    }

    func testRejectsTheEndpointFallbackToADifferentBot() throws {
        let state = try snapshot(#""bot":"bot-a", "sessions":["new-part"]"#, key: "mood-b")
        XCTAssertFalse(state.belongs(to: "new-part", botID: "bot-a"))
    }
}
