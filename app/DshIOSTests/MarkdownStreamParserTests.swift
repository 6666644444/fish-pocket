import Foundation
import XCTest
@testable import DshIOS

final class MarkdownStreamParserTests: XCTestCase {
    func testLiveCrossIndexCardsStayPendingUntilDurableIdentityIsKnown() {
        let fence = "~~~firefly-view\r\n" + payload + "\r\n~~~"
        let before = "说明\r\n"
        let after = "后文"
        for index in 1..<fence.count {
            let pieces = [before + String(fence.prefix(index)), String(fence.dropFirst(index)) + "\r\n" + after]
            let safe = MarkdownBlock.liveDisplayText(pieces)
            XCTAssertEqual(safe, [before + "~~~firefly-view\n", after])
            XCTAssertFalse(safe.joined().contains("fallback"))
            XCTAssertTrue(MarkdownBlock.assistantDisplayParts(["content": .array(pieces.map(part))])[0]["text"].string?.contains(payload) == true)
        }
        let partial = [before + "~~~firefly-view\n{", "\"version\":", "1,"]
        XCTAssertEqual(MarkdownBlock.liveDisplayText(partial), [before + "~~~firefly-view\n", "", ""])
        XCTAssertEqual(MarkdownBlock.liveDisplayText(["A", "B"]), ["A", "B"])
        XCTAssertEqual(MarkdownBlock.liveDisplayText([fence, "\n" + after]), [fence, "\n" + after])
        XCTAssertEqual(MarkdownBlock.liveDisplayText(["~~~markdown\n", fence, "\n~~~"]), ["~~~markdown\n", fence, "\n~~~"])
    }

    func testExternalImageLinksAreExplicitAndCodeStaysLiteral() {
        let web = "https://example.org/a.png"
        XCTAssertEqual(MarkdownBlock.parse("![示意图](\(web))"), [.image(alt: "示意图", destination: web)])
        XCTAssertEqual(MarkdownBlock.parse("![示意图](file.png)"), [.image(alt: "示意图", destination: "file.png")])
        let quoted = "`![示意图](\(web))`"
        XCTAssertEqual(MarkdownBlock.parse(quoted), [.paragraph(quoted)])
        for bad in ["data:image/png;base64,AA", "javascript:alert", "https://user:pass@example.org/p", "file:/private", "https:/relative"] {
            XCTAssertNil(MarkdownBlock.imageLink(bad))
        }
    }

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
        let oversized = String(repeating: "中🌱", count: 45_000)
        XCTAssertEqual(parser.blocks(for: oversized), [.paragraph(oversized)])
        let next = oversized + "\n\n## 完整结尾\n"
        XCTAssertEqual(parser.blocks(for: next), [.paragraph(oversized), .heading(2, "完整结尾")])
        let cost = parser.parsedByteCount
        XCTAssertEqual(parser.blocks(for: next + "末行"), MarkdownBlock.parse(next + "末行"))
        XCTAssertEqual(parser.parsedByteCount - cost, "末行".utf8.count)
        parser.reset()
        XCTAssertEqual(parser.parsedByteCount, 0)
        XCTAssertEqual(parser.blocks(for: ""), [])
    }

    private let payload = #"{"version":1,"fallback":"可读说明","root":{"type":"text","text":"内容"}}"#

    private func part(_ text: String) -> JSON { ["type": "text", "text": .string(text)] }

    func testEveryStreamPrefixMatchesFinalParserAndRewrites() {
        let parser = MarkdownStreamParser()
        let source = [
            "# 开始", "中文 e\u{301} 🧑🏽‍💻", "接续", "", "> 引用", "> 第二行", "- [x] 完成", "  3. 子项",
            "前 ![图](file.png) 后", "别误取 ![网页](https://example.org/1)", "---",
            "$$", "a+b", "=c", "$$", "\\[", "x^2 + y^2", "\\]", "$$ 未闭合", "普通段落", "",
            "| 城市 | 票价 |", "| :--- | ---: |", "| 北\\|京 | 8 |", "| 杭州 | 10 |", "",
            "````markdown", "```firefly-view", payload, "```", "````",
            "~~~firefly-view", payload, "~~~~", "```schemaJson", "{}", "```", "",
            "```firefly-view", payload, "```invalid", "正文", "```firefly-view", payload, "```",
        ].joined(separator: "\r\n")
        var prefix = ""
        // Include an isolated CR before LF, and Unicode scalars that extend a grapheme.
        for scalar in source.unicodeScalars {
            prefix.unicodeScalars.append(scalar)
            XCTAssertEqual(parser.blocks(for: prefix), MarkdownBlock.parse(prefix), "UTF-8 offset \(prefix.utf8.count)")
        }
        for changed in [source.replacingOccurrences(of: "开始", with: "改写"),
                        "é\n\n原文", "e\u{301}\n\n原文", "e\u{301}\n\n原文变更", "", source] {
            let result = parser.blocks(for: changed)
            XCTAssertEqual(result, MarkdownBlock.parse(changed))
            if changed.hasPrefix("é"), case .paragraph(let first)? = result.first {
                XCTAssertEqual(Array(first.utf8), Array(changed.prefix(1).utf8))
            }
        }
    }

    func testLongStreamOnlyParsesNewLinesAndMutableTail() {
        let parser = MarkdownStreamParser()
        var text = ""
        var fullBytes = 0
        var chunks = (0..<80).map { "## 第 \($0) 段\n正文 \($0)\n\n" }
        chunks.append("````swift\n")
        chunks += (0..<100).map { "let value\($0) = \($0)\n" }
        chunks += ["````\n", "| 名字 | 分数 |\n", "| --- | --- |\n"]
        chunks += (0..<100).map { "| 第 \($0) 项 | \($0) |\n" }
        chunks += ["\n", "~~~firefly-view\n", payload + "\n", "~~~\n", "末", "行"]
        var blockCount = 0
        let started = ProcessInfo.processInfo.systemUptime
        for chunk in chunks {
            text += chunk
            fullBytes += text.utf8.count
            blockCount += parser.blocks(for: text).count
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        var replay = ""
        var replayCount = 0
        let replayStarted = ProcessInfo.processInfo.systemUptime
        for chunk in chunks {
            replay += chunk
            replayCount += MarkdownBlock.parse(replay).count
        }
        let replayElapsed = ProcessInfo.processInfo.systemUptime - replayStarted
        XCTAssertEqual(blockCount, replayCount)
        let parsed = parser.parsedByteCount
        XCTAssertEqual(parser.blocks(for: text), MarkdownBlock.parse(text))
        XCTAssertEqual(parser.parsedByteCount, parsed, "Identical snapshots must do no Markdown work")
        XCTAssertLessThanOrEqual(parsed, text.utf8.count + "| 名字 | 分数 |\n末".utf8.count)
        XCTAssertLessThan(parsed * 50, fullBytes)
        print("Markdown stream snapshots=\(chunks.count) parsedUTF8=\(parsed) fullReplayUTF8=\(fullBytes) incrementalSeconds=\(elapsed) fullReplaySeconds=\(replayElapsed)")
    }

    func testWideFencesKeepExamplesLiteralAcrossDisplayParts() {
        for marker in ["`", "~"] {
            let inner = String(repeating: marker, count: 3)
            let outer = inner + marker
            let start = outer + "markdown\r\n"
            let layout = inner + "firefly-view\r\n" + payload + "\r\n" + inner
            let legacy = inner + "schemaJson\r\n{}\r\n" + inner
            let end = "\r\n" + outer
            let body = layout + "\r\n" + legacy
            let example = start + body + end
            XCTAssertEqual(MarkdownBlock.parse(example), [.code("markdown", body.replacingOccurrences(of: "\r\n", with: "\n"))])
            XCTAssertEqual(MarkdownBlock.replacingIntelligentLayoutsForSpeech(in: example), example)
            XCTAssertEqual(MarkdownBlock.replacingIntelligentLayouts(in: example), example)
            for ending in [end, ""] {
                let parts = [part(start), part(layout), part("\r\n"), part(legacy), part(ending)]
                let message: JSON = ["role": "assistant", "content": .array(parts)]
                let display = MarkdownBlock.assistantDisplayParts(message)
                let visible = display.compactMap { $0["text"].string }
                XCTAssertEqual(visible.joined(), start + body + ending)
                XCTAssertEqual(visible.flatMap { MarkdownBlock.parse($0) }, MarkdownBlock.parse(start + body + ending))
                XCTAssertEqual(message["content"].array, parts)
            }
        }
    }

    func testUnclosedLegacySchemaAndMalformedFencesStayInert() {
        let parser = MarkdownStreamParser()
        let legacy = "````schemaJson\n{}"
        XCTAssertEqual(parser.blocks(for: legacy), [.code(nil, "{}")])
        XCTAssertEqual(parser.blocks(for: legacy + "\n```"), [.code(nil, "{}\n```")])
        XCTAssertEqual(parser.blocks(for: legacy + "\n````extra\n之后"), [.code(nil, "{}"), .paragraph("之后")])
        XCTAssertEqual(parser.blocks(for: legacy + "\n`````\n"), [.code("schemaJson", "{}")])
        let bad = "~~~firefly-view\n" + payload + "\n~~~invalid\n后文"
        XCTAssertEqual(parser.blocks(for: bad), [.intelligentLayout(payload, closed: false, endsAtEOF: false, ordinal: 0),
                                                 .paragraph("后文")])
        XCTAssertEqual(MarkdownBlock.replacingIntelligentLayouts(in: bad), "可读说明\n后文")
        XCTAssertEqual(MarkdownBlock.parse("```swift\n1\n```code\n2\n```"), [.code("swift", "1\n```code\n2")])
    }

    func testReadableAndSpokenFencesConsumeOnlyOriginalSpans() {
        let valid = "~~~firefly-view\n" + payload + "\n~~~"
        for marker in ["```", "~~~"] {
            let open = marker + "firefly-view\n"
            let incomplete = open + payload
            let malformed = incomplete + "\n" + marker + "invalid"
            let broken = open + String(payload.dropLast()) + "\n" + marker
            let cases = [
                (incomplete, "可读说明"),
                (valid + "\n中间\n" + incomplete, "可读说明\n中间\n可读说明"),
                (malformed + "\n" + valid + "\n尾声", "可读说明\n可读说明\n尾声"),
                (valid + "\n" + malformed + "\n尾声", "可读说明\n可读说明\n尾声"),
                ("前文\n" + broken + "\n后文", "前文\n后文"),
                (open + "{\"token\":\"secret\"}\n" + marker, ""),
                (valid + "\n" + open + "{\"token\":\"secret\"", "可读说明"),
            ]
            for (source, expected) in cases {
                XCTAssertEqual(MarkdownBlock.replacingIntelligentLayouts(in: source), expected)
                XCTAssertEqual(MarkdownBlock.replacingIntelligentLayoutsForSpeech(in: source), expected)
            }
            // A decoded summary is text. It must not open display math around a later code sample.
            let math = valid.replacingOccurrences(of: "可读说明", with: "$$")
            let code = marker + "swift\nsecret\n" + marker
            let reply = [math, code, "$$", "后文"].joined(separator: "\n")
            XCTAssertEqual(MarkdownBlock.replacingIntelligentLayouts(in: reply), "$$\n" + code + "\n$$\n后文")
            XCTAssertEqual(MarkdownBlock.replacingIntelligentLayoutsForSpeech(in: reply, omittingCode: true),
                           "$$\n$$\n后文")
        }
    }

    func testSparseTableHasBoundedStorageAndReachablePages() throws {
        let header = "|" + String(repeating: "H|", count: 64) + "\n|" + String(repeating: "---|", count: 64) + "\n"
        let stream = MarkdownStreamParser()
        let sparse = header + String(repeating: "|\n", count: 20_000)
        XCTAssertEqual(sparse.utf8.count, 40_388)
        _ = stream.blocks(for: header + "|\n|\n|")
        let source = sparse + "| 尾行 | 9 |\n\n之后\n~~~firefly-view\n" + payload + "\n~~~"
        let blocks = stream.blocks(for: source)
        XCTAssertEqual(blocks, MarkdownBlock.parse(source))
        guard case .table(let rows)? = blocks.first else { return XCTFail("Missing table") }
        XCTAssertEqual(rows.count, 20_002)
        XCTAssertLessThanOrEqual(rows.reduce(0) { $0 + $1.count }, 64 + 256 + 2)
        XCTAssertEqual(blocks.dropFirst().first, .paragraph("之后"))
        XCTAssertEqual(blocks.last, .intelligentLayout(payload, closed: true, endsAtEOF: true, ordinal: 0))
        let last = try XCTUnwrap(MarkdownBlock.TablePage(rows: rows, requested: .max))
        XCTAssertEqual(last.index, last.count - 1)
        XCTAssertEqual(last.rowIndices.last, rows.count - 1)
        XCTAssertEqual(rows.last?.prefix(2).map { $0 }, ["尾行", "9"])
        var next = 1
        for index in 0..<last.count {
            let page = try XCTUnwrap(MarkdownBlock.TablePage(rows: rows, requested: index))
            XCTAssertEqual(page.rowIndices.first, 0)
            XCTAssertLessThanOrEqual(page.rowIndices.count * page.columns, 256)
            for row in page.rowIndices.dropFirst() {
                XCTAssertEqual(row, next)
                next += 1
            }
        }
        XCTAssertEqual(next, rows.count)
        XCTAssertNil(MarkdownBlock.TablePage(rows: [Array(repeating: "wide", count: 65)], requested: 0))
        let wideHeader = "|" + String(repeating: "H|", count: 65) + "\n|"
            + String(repeating: "---|", count: 65) + "\n| value |\n"
        XCTAssertEqual(MarkdownBlock.parse(wideHeader), [.code("markdown", wideHeader)])
        XCTAssertEqual(stream.blocks(for: wideHeader), [.code("markdown", wideHeader)])
        let short = try XCTUnwrap(MarkdownBlock.TablePage(rows: [["a", "b"], ["1"]], requested: last.index))
        XCTAssertEqual(short.rowIndices, [0, 1])
        XCTAssertEqual(short.count, 1)
        XCTAssertEqual(stream.blocks(for: header + "| 甲"), MarkdownBlock.parse(header + "| 甲"))
    }

    func testWideTableKeepsLiteralRowsAndLineEndingsAcrossStreamingAndHistory() {
        for newline in ["\n", "\r\n"] {
            let head = "  |" + String(repeating: "H|", count: 65) + "  "
            let rule = "|" + String(repeating: ":---:|", count: 65)
            let lines = [head, rule, "| ![原样](pic.png) | A\\|B |", "  | 尾行 | 9 |  "]
            let table = lines.joined(separator: newline)
            let before = "导语" + newline
            let after = "之后" + newline + "~~~firefly-view" + newline + payload + newline + "~~~"
            let stream = MarkdownStreamParser()
            for raw in [table, table + newline, head + newline + rule, head + newline + rule + newline] {
                let expected: [MarkdownBlock] = [.code("markdown", raw)]
                XCTAssertEqual(MarkdownBlock.parse(raw), expected)
                XCTAssertEqual(stream.blocks(for: raw), expected)
            }
            var source = ""
            for chunk in [before, head, newline, rule, newline, lines[2], newline, lines[3], newline,
                          "之后", newline, "~~~firefly-view", newline, payload, newline, "~~~"] {
                source += chunk
                XCTAssertEqual(stream.blocks(for: source), MarkdownBlock.parse(source))
            }
            let expected: [MarkdownBlock] = [.paragraph("导语"), .code("markdown", table + newline),
                                              .paragraph("之后"), .intelligentLayout(payload, closed: true, endsAtEOF: true, ordinal: 0)]
            XCTAssertEqual(source, before + table + newline + after)
            XCTAssertEqual(stream.blocks(for: source), expected)
            XCTAssertEqual(MarkdownBlock.parse(source), expected)
            let changed = source.replacingOccurrences(of: "尾行", with: "改写")
            XCTAssertEqual(stream.blocks(for: changed), MarkdownBlock.parse(changed))
            let literal = head + newline + rule + newline + String(repeating: "|" + newline, count: 1024)
            XCTAssertEqual(stream.blocks(for: literal + "~~~firefly-view\n" + payload + "\n~~~"),
                           [.code("markdown", literal), .intelligentLayout(payload, closed: true, endsAtEOF: true, ordinal: 0)])
        }
    }

    func testTableDelimiterEscapesAndStreamingRowWidths() {
        let parser = MarkdownStreamParser()
        let header = "| 方案 | 成本 | 说明 |\n| :--- | ---: | :---: |\n"
        let labels = ["方案", "成本", "说明"]
        for tail in ["|", "| A", "| A |", "| A | 1 |", "| A | 1 | `a|b`"] {
            let result = parser.blocks(for: header + tail)
            XCTAssertEqual(result, MarkdownBlock.parse(header + tail))
            guard case .table(let rows)? = result.first else { return XCTFail("Lost table at \(tail)") }
            XCTAssertEqual(rows.first, labels)
            XCTAssertEqual(rows.last?.count, labels.count)
        }
        XCTAssertEqual(parser.blocks(for: header + "| A\\|B | 1 | `a|b` |\n下文"),
                       [.table([labels, ["A|B", "1", "`a|b`"]]), .paragraph("下文")])
        XCTAssertEqual(MarkdownBlock.parse("方案 | 价格\n--- | ---\n甲 | 20"), [.table([["方案", "价格"], ["甲", "20"]])])
        for invalid in ["| --- |", "| --- | 说明 --- |", "| ----- | --- | ---- |"] {
            let text = "| A | B |\n" + invalid
            XCTAssertEqual(MarkdownBlock.parse(text), [.paragraph(text)])
        }
    }

    func testFenceWidthsAndOrdinalsSurviveProjectionAndCopy() {
        let card = "````firefly-view\n" + payload + "\n`````"
        let parser = MarkdownStreamParser()
        var source = ""
        for index in 0...IntelligentLayout.cardLimit {
            source += card
            let current = parser.blocks(for: source)
            XCTAssertEqual(current.last, .intelligentLayout(payload, closed: true, endsAtEOF: true, ordinal: index))
            source += "  \n"
            XCTAssertEqual(parser.blocks(for: source).last, .intelligentLayout(payload, closed: true, endsAtEOF: false, ordinal: index))
        }
        XCTAssertEqual(MarkdownBlock.replacingIntelligentLayouts(in: source),
                       String(repeating: "可读说明\n", count: IntelligentLayout.cardLimit + 1))
        for cut in card.indices.dropFirst() {
            let parts = [part(String(card[..<cut])), part(String(card[cut...]) + "\n尾声")]
            let display = MarkdownBlock.assistantDisplayParts(["content": .array(parts)])
            XCTAssertEqual(display, [part(card), part("\n尾声")])
        }
    }
}
