import XCTest
import UIKit
@testable import DshIOS

final class ChatMoodSnapshotTests: XCTestCase {
    func testHistoryShowsSignedDeltasAndKeepsOlderEntriesReadable() throws {
        let entry = try JSONDecoder().decode(ChatMoodSnapshot.Change.self, from: Data(
            #"{ "at": 1, "mood": 61, "delta": 3, "dimsDelta": {"happy": 5, "sad": -2, "calm": 0} }"#.utf8
        ))
        XCTAssertEqual(entry.delta.map(ChatMoodSnapshot.Change.signed), "+3")
        let changes = entry.dimensionChanges(labels: ["happy": "高兴"])
        XCTAssertEqual(changes.map(\.label), ["高兴", "难过"])
        XCTAssertEqual(changes.map { ChatMoodSnapshot.Change.signed($0.delta) }, ["+5", "-2"])
        let older = try JSONDecoder().decode(ChatMoodSnapshot.Change.self, from: Data(#"{"at":1,"mood":61}"#.utf8))
        XCTAssertNil(older.delta)
        XCTAssertTrue(older.dimensionChanges(labels: [:]).isEmpty)
    }

    func testAppBundleContainsTheOriginalOrnamentForEveryMood() {
        for name in ["feiyu", "feiyu-great", "feiyu-good", "feiyu-worry", "feiyu-sad",
                     "face-great", "face-good", "face-ok", "face-worry", "face-sad"] {
            let url = EnginePaths.real("/opt/dsh/nodejs-project/chat-plugins/dsh-feiyu-mood/assets/\(name).png")
            XCTAssertNotNil(UIImage(contentsOfFile: url.path), name)
        }
    }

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
