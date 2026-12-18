import XCTest
@testable import DshIOS

final class MarkdownStreamParserTests: XCTestCase {
    func testPartialFenceRemainsInertAndCompletesAfterClosingLine() {
        let parser = MarkdownStreamParser()
        let prefix = "说明\n\n```firefly-view\n{\"version\":1,\"fallback\":\"稍后\",\"root\":"
        let partial = parser.blocks(for: prefix)
        guard partial.count == 2 else { return XCTFail("expected prose and a pending card") }
        if case .intelligentLayout(_, let closed, let eof, _) = partial[1] {
            XCTAssertFalse(closed)
            XCTAssertTrue(eof)
        } else { XCTFail("partial fence was not preserved") }

        let complete = prefix + "{\"type\":\"text\",\"text\":\"完成\"}}\n```\n\n结束"
        let blocks = parser.blocks(for: complete)
        XCTAssertEqual(blocks.count, 3)
        guard case .intelligentLayout(_, true, false, 0) = blocks[1] else {
            return XCTFail("closed card did not become stable")
        }
        guard case .paragraph("结束") = blocks[2] else { return XCTFail("trailing prose moved") }
    }

    func testResetDropsOldSnapshotAndOversizedInputIsBounded() {
        let parser = MarkdownStreamParser()
        _ = parser.blocks(for: "旧内容")
        parser.reset()
        guard case .paragraph("新内容") = parser.blocks(for: "新内容").first else {
            return XCTFail("reset retained old content")
        }
        let oversized = String(repeating: "x", count: 300_000)
        let bounded = parser.blocks(for: oversized)
        guard case .paragraph(let text) = bounded.first else { return XCTFail("oversized text lost") }
        XCTAssertLessThanOrEqual(text.utf8.count, 256 * 1024)
    }
}
