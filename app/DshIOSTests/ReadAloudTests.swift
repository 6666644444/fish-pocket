import Foundation
import XCTest
@testable import DshIOS

final class ReadAloudTests: XCTestCase {
    private let payload = #"{"version":1,"fallback":"可读说明","root":{"type":"text","text":"内容"}}"#

    @MainActor
    func testPlainRedactsMalformedAndUnfinishedLayoutFences() {
        let malformed = "~~~firefly-view\n" + payload + "\n~~~invalid\n后文"
        let speech = ReadAloud.plain(malformed)
        XCTAssertFalse(speech.contains(payload))
        XCTAssertFalse(speech.contains("invalid"))
        XCTAssertTrue(speech.contains("可读说明"))
        XCTAssertTrue(speech.contains("后文"))

        let unfinished = "```firefly-view\n" + payload
        XCTAssertFalse(ReadAloud.plain(unfinished).contains(payload))

        let damaged = "~~~firefly-view\n{\"token\":\"secret\"}\n~~~\n后文"
        let damagedSpeech = ReadAloud.plain(damaged)
        XCTAssertFalse(damagedSpeech.contains("secret"))
        XCTAssertTrue(damagedSpeech.contains("后文"))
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
        let secret = "~~~firefly-view\n{\"version\":1,\"fallback\":\"api_key=sk-test-secret-abcdefghijklmnop123\",\"root\":{\"type\":\"text\",\"text\":\"内容\"}}\n~~~"
        let speech = ReadAloud.plain(secret)
        XCTAssertFalse(speech.contains("sk-test-secret-abcdefghijklmnop123"))
        XCTAssertTrue(speech.contains("•"))
    }

    @MainActor
    func testPlainRemovesBacktickAndUnclosedCodeFences() {
        let nested = "````markdown\n```firefly-view\n" + payload + "\n```\n````\n后文"
        XCTAssertEqual(ReadAloud.plain(nested), "后文")
        XCTAssertEqual(ReadAloud.plain("前文\n~~~swift\nsecret\n~~~\n后文"), "前文\n后文")
        XCTAssertEqual(ReadAloud.plain("前文\n```swift\nsecret"), "前文")
    }
}
