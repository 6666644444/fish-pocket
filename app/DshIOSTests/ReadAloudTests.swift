import Foundation
import XCTest
@testable import DshIOS

final class ReadAloudTests: XCTestCase {
    private let payload = #"{"version":1,"fallback":"可读说明","root":{"type":"text","text":"内容"}}"#

    @MainActor
    func testPlainRedactsMalformedAndUnfinishedLayoutFences() {
        let valid = "~~~firefly-view\n" + payload + "\n~~~"
        for marker in ["```", "~~~"] {
            let open = marker + "firefly-view\n"
            let unfinished = open + payload
            let malformed = unfinished + "\n" + marker + "invalid"
            XCTAssertEqual(ReadAloud.plain(malformed + "\n后文"), "可读说明\n后文")
            XCTAssertEqual(ReadAloud.plain(valid + "\n" + unfinished), "可读说明\n可读说明")
            XCTAssertEqual(ReadAloud.plain(valid + "\n" + malformed + "\n后文"), "可读说明\n可读说明\n后文")
            let damaged = open + String(payload.dropLast()) + "\n" + marker
            XCTAssertEqual(ReadAloud.plain("前文\n" + damaged + "\n后文"), "前文\n后文")
            XCTAssertEqual(ReadAloud.plain(open + "{\"token\":\"secret\"}"), "")
        }
    }

    @MainActor
    func testPlainRemovesWideAndTildeCodeFencesWithoutReadingNestedCards() {
        let nested = "~~~~markdown\n~~~firefly-view\n" + payload + "\n~~~\n~~~~\n后文"
        let speech = ReadAloud.plain(nested)
        XCTAssertFalse(speech.contains(payload))
        XCTAssertFalse(speech.contains("firefly-view"))
        XCTAssertEqual(speech, "后文")
    }

    @MainActor
    func testPlainMasksSensitiveLayoutFallbacks() {
        let body = payload.replacingOccurrences(of: "可读说明", with: #"示例 sk-\u0031abcdefghijabcdefghijabcdefghij"#)
        XCTAssertNil(SecretMask.masked(body))
        for marker in ["```", "~~~"] {
            for end in ["", "\n" + marker, "\n" + marker + "invalid"] {
                let source = marker + "firefly-view\n" + body + end
                let speech = ReadAloud.plain(source)
                XCTAssertEqual(speech, AssistantTurnView.readableMenuText(source))
                XCTAssertTrue(speech.contains("•"))
                XCTAssertFalse(speech.contains("abcdefghij"))
            }
        }
    }

    @MainActor
    func testPlainRemovesBacktickAndUnclosedCodeFences() {
        let nested = "````markdown\n```firefly-view\n" + payload + "\n```\n````\n后文"
        XCTAssertEqual(ReadAloud.plain(nested), "后文")
        XCTAssertEqual(ReadAloud.plain("前文\n~~~swift\nsecret\n~~~\n后文"), "前文\n后文")
        XCTAssertEqual(ReadAloud.plain("前文\n```swift\nsecret"), "前文")
        let math = payload.replacingOccurrences(of: "可读说明", with: "$$")
        let reply = ["~~~firefly-view", math, "~~~", "```swift", "secret", "```", "$$", "后文"]
        XCTAssertEqual(ReadAloud.plain(reply.joined(separator: "\n")), "$$\n$$\n后文")
    }

    func testLiveCallHidesSplitFencesWithoutClosingOnEmbeddedMarkers() {
        for marker in ["~", "`"] {
            let fence = String(repeating: marker, count: 4)
            var inline = SpeakableStream()
            let example = "示例：" + fence + "x" + fence + "，后文"
            XCTAssertEqual(inline.take(example), example)
            let body = "正文\n" + fence + "firefly-view\n" + payload + "\n" + String(fence.dropLast())
                + "\nsecret\n" + fence + "  \n尾声"
            for boundary in body.indices {
                var stream = SpeakableStream()
                let head = stream.take(String(body[..<boundary]))
                let tail = stream.take(String(body[boundary...]))
                XCTAssertEqual(head + tail, "正文\n尾声")
            }
            var unfinished = SpeakableStream()
            XCTAssertEqual(unfinished.take("普通~内容\n" + fence + "firefly-view\n" + payload), "普通~内容\n")
            XCTAssertEqual(unfinished.take("\n" + fence + "invalid\nsecret"), "")
        }
    }
}
