import XCTest
@testable import DshIOS

final class IntelligentLayoutTests: XCTestCase {
    private func payload(_ root: String, version: String = "1") -> String {
        #"{"version":\#(version),"fallback":"可读说明","root":\#(root)}"#
    }

    func testMixedLayoutAdmitsBoundedLocalCalculator() throws {
        let code = payload(#"{"type":"stack","children":[{"type":"slider","id":"amount","label":"金额","min":1,"max":100,"step":1,"value":4},{"type":"metric","label":"两倍","value":{"=":"amount * 2"}},{"type":"toggle","id":"on","label":"启用"}]}"#)
        let result = try XCTUnwrap(IntelligentLayout.decode(code))
        XCTAssertEqual(result.root?["children"].array.count, 3)
        XCTAssertEqual(result.fallback, "可读说明")
    }

    func testInvalidOrUnknownPresentationFallsBackWithoutActions() throws {
        let invalid = [
            #"{"type":"html","html":"<b>仅占位</b>"}"#,
            #"{"type":"form","fields":[]}"#,
            #"{"type":"text","text":"显示","onTap":"submit"}"#,
            #"{"type":"number","id":"amount","label":"金额","min":3,"max":1,"step":1}"#,
            #"{"type":"number","id":"amount","label":"金额","min":0,"max":10,"step":1,"value":100}"#,
            #"{"type":"choice","id":"choice","label":"选择","options":[{"label":"甲","value":"a"},{"label":"乙","value":"a"}]}"#,
            #"{"type":"progress","percent":1e20}"#,
            #"{"type":"table","columns":[{"label":"一"},{"label":"二"}],"rows":[["一"]]}"#,
            #"{"type":"chart","kind":"donut","categories":["甲","乙"],"series":[{"name":"类别","values":[0,0]}]}"#,
            #"{"type":"stack","children":[{"type":"toggle","id":"a","label":"甲"},{"type":"toggle","id":"a","label":"乙"}]}"#,
            #"{"type":"metric","label":"表达式","value":{"=":"1 +"}}"#,
        ]
        for root in invalid {
            let result = try XCTUnwrap(IntelligentLayout.decode(payload(root)))
            XCTAssertEqual(result.fallback, "可读说明")
            XCTAssertNil(result.root, root)
        }
        XCTAssertNil(IntelligentLayout.decode(payload(#"{"type":"text","text":"可读"}"#, version: "2"))?.root)
    }

    func testPayloadDepthAndBytesBoundBeforeDecoding() {
        let deep = String(repeating: "[", count: 100) + "0" + String(repeating: "]", count: 100)
        XCTAssertNil(IntelligentLayout.decode(payload(deep)))
        XCTAssertNil(IntelligentLayout.decode(String(repeating: "x", count: 15_000)))
        XCTAssertNil(IntelligentLayout.decode("{\"version\":1"))
        XCTAssertNotNil(IntelligentLayout.decode(payload(#"{"type":"text","text":"[\"]"}"#))?.root)
    }

    func testFenceCompletesOnlyOnItsOwnLineAndKeepsAdjacentMarkdown() {
        let fenced = MarkdownBlock.parse("Before\n```firefly-view\n{}\n```\nAfter")
        XCTAssertEqual(fenced.count, 3)
        guard fenced.count == 3,
              case .paragraph("Before") = fenced[0],
              case .intelligentLayout("{}", true, false, 0) = fenced[1],
              case .paragraph("After") = fenced[2] else { return XCTFail("Closed card must stay between text blocks") }

        let unfinished = MarkdownBlock.parse("```firefly-view\n{}")
        guard let block = unfinished.first,
              case .intelligentLayout(_, false, true, 0) = block else { return XCTFail("An opening code fence is not a live card") }
        let malformed = MarkdownBlock.parse("```firefly-view\n{}\n```trailing\nAfter")
        guard malformed.count == 2,
              case .intelligentLayout(_, false, false, 0) = malformed[0],
              case .paragraph("After") = malformed[1] else { return XCTFail("Invalid card must not swallow the rest of the reply") }

        let eof = MarkdownBlock.parse("```firefly-view\n{}\n```")
        guard let tail = eof.first,
              case .intelligentLayout("{}", true, true, 0) = tail else { return XCTFail("Live tail awaits a line break or completion") }
    }

    func testChartAndDiagramOnlyAdmitUnderstoodBoundedData() {
        let chart = #"{"type":"chart","kind":"line","categories":["甲","乙"],"series":[{"name":"变化","values":[1,{"=":"n * 2"}]}]}"#
        XCTAssertNil(IntelligentLayout.decode(payload(chart))?.root)
        let liveChart = payload(#"{"type":"stack","children":[\#(chart),{"type":"slider","id":"n","label":"倍数","min":1,"max":5,"step":1}]}"#)
        XCTAssertNotNil(IntelligentLayout.decode(liveChart)?.root)
        let diagram = payload(#"{"type":"diagram","summary":"斜线","shapes":[{"kind":"line","x":0,"y":0,"x2":1,"y2":1}],"animate":true}"#)
        XCTAssertNotNil(IntelligentLayout.decode(diagram)?.root)
        let badDiagram = diagram.replacingOccurrences(of: #""x2":1"#, with: #""x2":2"#)
        XCTAssertNil(IntelligentLayout.decode(badDiagram)?.root)
        XCTAssertNil(IntelligentLayout.decode(diagram.replacingOccurrences(of: #""y2":1"#, with: #""y2":1,"link":"https://example.org""#))?.root)
        let row = "[0,0,0,0,0,0]"
        let rows = Array(repeating: row, count: 12).joined(separator: ",")
        let columns = Array(repeating: #"{"label":"N"}"#, count: 6).joined(separator: ",")
        let table = #"{"type":"table","columns":[\#(columns)],"rows":[\#(rows)]}"#
        let threeTables = Array(repeating: table, count: 3).joined(separator: ",")
        let fourTables = Array(repeating: table, count: 4).joined(separator: ",")
        XCTAssertNotNil(IntelligentLayout.decode(payload(#"{"type":"stack","children":[\#(threeTables)]}"#))?.root)
        XCTAssertNil(IntelligentLayout.decode(payload(#"{"type":"stack","children":[\#(fourTables)]}"#))?.root)
    }

    func testChoiceIdentifiersCanDriveLocalFormula() throws {
        let layout = payload(#"{"type":"stack","children":[{"type":"choice","id":"mode","label":"方案","options":[{"value":"standard","label":"标准"},{"value":"special","label":"特惠"}]},{"type":"metric","label":"价格","value":{"=":"mode == 'special' ? 8 : 10"}}]}"#)
        let root = try XCTUnwrap(IntelligentLayout.decode(layout)?.root)
        let expression = try XCTUnwrap(root["children"][1]["value"]["="].string)
        XCTAssertEqual(ViewFormula.Scope(inputs: ["mode": "special"], lets: .null).value(of: expression), .number(8))
        XCTAssertEqual(ViewFormula.Scope(inputs: ["mode": "standard"], lets: .null).value(of: expression), .number(10))
        XCTAssertNil(IntelligentLayout.decode(layout.replacingOccurrences(of: "'special'", with: "'arbitrary prose'"))?.root)
        XCTAssertNil(IntelligentLayout.decode(layout.replacingOccurrences(of: #""id":"mode""#, with: #""id":"true""#))?.root)
    }

    func testSpeechIncludesLayoutSummaryButNotItsJSON() {
        let body = payload(#"{"type":"text","text":"不直接朗读组件源码"}"#)
        for fence in ["```", "~~~"] {
            let reply = "Before\n\(fence)firefly-view\n\(body)\n\(fence)\nAfter"
            XCTAssertEqual(MarkdownBlock.replacingIntelligentLayoutsForSpeech(in: reply), "Before\n可读说明\nAfter")
        }
        let plain = "Plain `text` and a fenced block.\n```js\n42\n```"
        XCTAssertEqual(MarkdownBlock.replacingIntelligentLayoutsForSpeech(in: plain), plain)
    }

    func testReadableCopyAndSpreadsheetLabels() {
        let plain = "Start\n~~~js\n7\n~~~"
        let reply = plain + "\n~~~firefly-view\n" + payload(#"{"type":"text","text":"inside"}"#) + "\n~~~\nEnd"
        XCTAssertEqual(MarkdownBlock.replacingIntelligentLayouts(in: reply) { "[\($0)]" },
                       plain + "\n[可读说明]\nEnd")
        XCTAssertEqual(IntelligentLayout.spreadsheetLabel("预计\t数值\r\n（元）"), "预计 数值 （元）")
        XCTAssertEqual(IntelligentLayout.spreadsheetLabel("  =12+1"), "'  =12+1")
        XCTAssertEqual(IntelligentLayout.spreadsheetLabel("@指标"), "'@指标")
        XCTAssertEqual(IntelligentLayout.spreadsheetLabel("方案 A"), "方案 A")
        XCTAssertEqual(IntelligentLayout.spreadsheetNumber(12), "12")
        XCTAssertEqual(Double(IntelligentLayout.spreadsheetNumber(1.2345678901)), 1.2345678901)
        XCTAssertEqual(Double(IntelligentLayout.spreadsheetNumber(1e-20)), 1e-20)
        XCTAssertNil(IntelligentLayout.decode(payload(#"{"type":"metric","label":"X","value":{"=":"format(1e999,2)"}}"#))?.root)
        XCTAssertNil(IntelligentLayout.decode(payload(#"{"type":"metric","label":"X","value":{"=":"missing * 2"}}"#))?.root)
        XCTAssertNil(IntelligentLayout.decode(payload(#"{"type":"slider","id":"n","label":"X","min":999999999999,"max":999999999999.001,"step":0.000001}"#))?.root)
    }

    func testLegacySchemaFencesKeepTheirExistingRoute() {
        let blocks = MarkdownBlock.parse("```schemaJson\n{}\n```")
        guard let block = blocks.first, case .code("schemaJson", "{}") = block else {
            return XCTFail("Existing native schema must not be redirected")
        }
    }

    // The ordinary-chat guide is a wire fixture, not a model response or device test.
    private var inlineSample: String {
        let code = #"{"version":1,"fallback":"2 件共 10 元","root":{"type":"stack","children":[{"type":"slider","id":"n","label":"件数","min":1,"max":10,"step":1,"value":2},{"type":"metric","label":"合计（元）","value":{"=":"n*5"}}]}}"#
        return ["```firefly-view", code, "```"].joined(separator: "\n")
    }

    private func textPart(_ text: String) -> JSON { ["type": "text", "text": .string(text)] }

    func testSplitInlineCardMatchesCompleteMessageAtEveryTextBoundary() throws {
        let source = inlineSample
        let original = textPart(source)
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(["content": [original]]), [original])
        for cut in source.indices.dropFirst() {
            let parts = [textPart(String(source[..<cut])), textPart(String(source[cut...]))]
            let message: JSON = ["role": "assistant", "content": .array(parts)]
            let displayed = MarkdownBlock.assistantDisplayParts(message)
            XCTAssertEqual(displayed, [original, .null])
            XCTAssertEqual(message["content"].array, parts, "Never rewrite provider history")
        }
        let text = try XCTUnwrap(MarkdownBlock.assistantDisplayParts(["content": .array(
            source.map { textPart(String($0)) }
        )]).first?["text"].string)
        guard case .intelligentLayout(let code, true, true, 0)? = MarkdownBlock.parse(text).first else {
            return XCTFail("The final delimiter can span text items")
        }
        let root = try XCTUnwrap(IntelligentLayout.cachedDecode(code)?.root)
        let formula = try XCTUnwrap(root["children"][1]["value"]["="].string)
        XCTAssertEqual(ViewFormula.Scope(inputs: ["n": 2], lets: .null).value(of: formula), .number(10))
        XCTAssertEqual(ViewFormula.Scope(inputs: ["n": 3], lets: .null).value(of: formula), .number(15))
        XCTAssertEqual(MarkdownBlock.replacingIntelligentLayouts(in: text), "2 件共 10 元")
    }

    func testSplitLayoutPreservesIdentityAndRejectsCrossingPhaseOrTool() {
        let first = textPart(String(inlineSample.prefix(32)))
        let last = textPart(String(inlineSample.dropFirst(32)))
        let sig: JSON = ["type": "text", "textSignature": #"{"v":1,"id":"m","phase":"final_answer"}"#]
        let other: JSON = ["type": "text", "textSignature": #"{"v":1,"id":"m","phase":"commentary"}"#]
        let next: JSON = ["type": "text", "textSignature": #"{"v":1,"id":"other","phase":"final_answer"}"#]
        func display(_ parts: [JSON], _ replay: [JSON]? = nil) -> [JSON] {
            let state: JSON = replay.map { ["blocks": .array($0)] } ?? .null
            return MarkdownBlock.assistantDisplayParts(["content": .array(parts), "source": ["replayState": state]])
        }
        let split = [first, last]
        XCTAssertEqual(display(split, [sig, sig]), [textPart(inlineSample), .null])
        for otherMetadata in [[sig, other], [sig, next], [sig], [sig, .null]] {
            XCTAssertEqual(display(split, otherMetadata), split)
        }
        let mixed: [JSON] = [
            ["type": "text", "phase": "commentary", "text": first["text"]],
            ["type": "text", "phase": "final_answer", "text": last["text"]],
        ]
        XCTAssertEqual(display(mixed), mixed)
        for barrier in ["reasoning", "tool-call", "image", "other"] {
            let parts: [JSON] = [first, ["type": .string(barrier)], last]
            XCTAssertEqual(display(parts), parts)
        }
        let unrelated = [textPart("first\n"), textPart("second\n")]
        XCTAssertEqual(display(unrelated), unrelated)
        let tail = textPart("\nend")
        XCTAssertEqual(display(unrelated + split + [tail]), unrelated + [textPart(inlineSample), .null, tail])
        XCTAssertEqual(display([first]), [first])
        XCTAssertEqual(display([last]), [last])
        let before = textPart("说明\r\n")
        let after = textPart("\r\n结尾")
        let crlf = inlineSample.replacingOccurrences(of: "\n", with: "\r\n")
        let crlfParts = [before, textPart(String(crlf.prefix(4))), textPart(String(crlf.dropFirst(4))), after]
        XCTAssertEqual(display(crlfParts), [before, textPart(crlf), .null, after])
        let intact = [before, textPart(crlf), after]
        XCTAssertEqual(display(intact), intact, "Do not move a complete card to another part's identity")
        let padded = [textPart("  "), textPart(crlf), textPart("  \n")]
        XCTAssertEqual(display(padded), padded)
        let tilde = inlineSample.replacingOccurrences(of: "```", with: "~~~")
        let chunks = [textPart(String(tilde.prefix(4))), textPart(String(tilde.dropFirst(4)))]
        XCTAssertEqual(display(chunks), [textPart(tilde), .null])
        // A provider can finish one card and begin another in the same text part.
        // Keep the tail at its original event index instead of moving a later card.
        let rest = String(inlineSample.dropFirst(32))
        let trailingCard = textPart(rest + "\n" + inlineSample)
        XCTAssertEqual(display([first, trailingCard]), [textPart(inlineSample), textPart("\n" + inlineSample)])
        let mixedTail = textPart(rest + "\n" + String(inlineSample.prefix(32)))
        XCTAssertEqual(display([first, mixedTail, last]), [textPart(inlineSample), textPart("\n" + inlineSample), .null])
        XCTAssertEqual(display([first, textPart(rest + "\r\n")]), [textPart(inlineSample + "\r\n"), .null])
        let user: JSON = ["role": "user", "content": .array(split)]
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(user), split)
        let external: JSON = ["source": ["kind": "tool"], "content": .array(split)]
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(external), split)
    }

    func testSplitLayoutKeepsStrictFenceAndValidatorLimits() {
        let parts = [textPart(String(inlineSample.prefix(30))), textPart(String(inlineSample.dropFirst(30)))]
        let corrupt = [parts[0], textPart(String(inlineSample.dropFirst(30)) + "extra")]
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(["content": .array(corrupt)]), corrupt)
        let outside = [textPart("```markdown\n")] + parts + [textPart("\n```")]
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(["content": .array(outside)]), outside)
        let invalid = inlineSample.replacingOccurrences(of: "n*5", with: "undeclared*5")
        let segments = [textPart(String(invalid.prefix(19))), textPart(String(invalid.dropFirst(19)))]
        let output = MarkdownBlock.assistantDisplayParts(["content": .array(segments)])
        guard case .intelligentLayout(let code, true, _, _)? = MarkdownBlock.parse(output[0]["text"].string ?? "").first else {
            return XCTFail("Invalid formula must still produce the declared fallback")
        }
        XCTAssertNil(IntelligentLayout.cachedDecode(code)?.root)
        XCTAssertEqual(IntelligentLayout.cachedDecode(code)?.fallback, "2 件共 10 元")
        let tooLarge = [textPart(String(repeating: "x", count: 65536) + "\n")] + parts
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(["content": .array(tooLarge)]), tooLarge)
        let four = textPart(String(repeating: inlineSample + "\n", count: 4))
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(["content": .array([four] + parts)]),
                       [four, textPart(inlineSample), .null])
    }

    func testSplitCardCannotResetNativeBudget() {
        let card = inlineSample
        let front = textPart("普通文字\n")
        let tail = textPart("\n独立结尾")
        func interactives(_ parts: [JSON]) -> Int {
            parts.compactMap { $0["text"].string }.flatMap { MarkdownBlock.parse($0) }.filter {
                guard case .intelligentLayout(let code, let closed, let atEnd, let index) = $0,
                      case .ready = IntelligentLayout.presentation(code, closed: closed, endsAtEOF: atEnd,
                                                                   ordinal: index, streaming: false) else { return false }
                return true
            }.count
        }
        for cut in [2, 17, 30, card.count - 1] {
            let first = textPart(String(card.prefix(cut)))
            let rest = String(card.dropFirst(cut))
            for count in [3, 4, 5, 11] {
                let insideClosingSegment = [first, textPart(rest + String(repeating: "\n" + card, count: count))]
                let separateSegments = [first, textPart(rest + "\n")] + Array(repeating: textPart(card + "\n"), count: count)
                for fragments in [insideClosingSegment, separateSegments] {
                    let original = [front] + fragments + [tail]
                    let rendered = MarkdownBlock.assistantDisplayParts(["content": .array(original)])
                    XCTAssertEqual(interactives(rendered), count + 1, "cut \(cut), count \(count)")
                    XCTAssertEqual(rendered.last, tail)
                    XCTAssertEqual(rendered.first, front)
                    XCTAssertEqual(rendered.count, original.count)
                    XCTAssertEqual(rendered.compactMap { $0["text"].string }.joined(),
                                   original.compactMap { $0["text"].string }.joined())
                }
            }
        }
        // Only the split itself changes. Keep tools, phases and independent IDs intact.
        let existing = Array(repeating: textPart(card), count: 5)
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(["content": .array(existing)]), existing)
        let partial = [textPart(String(card.prefix(30))), textPart(String(card.dropFirst(30)))]
        let tool: JSON = ["type": "tool-call", "id": "fixture"]
        let afterTool = partial + [tool] + existing
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(["content": .array(afterTool)]),
                       [textPart(card), .null, tool] + existing)
        let phaseFirst: JSON = ["type": "text", "textSignature": #"{"v":1,"id":"a","phase":"commentary"}"#]
        let phaseLast: JSON = ["type": "text", "textSignature": #"{"v":1,"id":"b","phase":"final_answer"}"#]
        let mixed = partial + existing
        let replay = [phaseFirst, phaseFirst] + Array(repeating: phaseLast, count: existing.count)
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts([
            "content": .array(mixed), "source": ["replayState": ["blocks": .array(replay)]],
        ]), [textPart(card), .null] + existing)
        // Joining fragments must never rescue a single oversized payload or a bad formula.
        let bad = card.replacingOccurrences(of: "n*5", with: "missing*5")
        let large = card.replacingOccurrences(of: "2 件共 10 元", with: String(repeating: "a", count: 12_289))
        for invalid in [bad, large] {
            let inputs = [textPart(String(repeating: card + "\n", count: 7)),
                          textPart(String(invalid.prefix(30))), textPart(String(invalid.dropFirst(30))),
                          textPart("\n" + card)]
            let result = MarkdownBlock.assistantDisplayParts(["content": .array(inputs)])
            XCTAssertEqual(interactives(result), 8)
            XCTAssertEqual(result[1], textPart(invalid))
            XCTAssertEqual(result[2], .null)
        }
    }

    func testAdjacentCardsAtTheFragmentBoundaryKeepAllIndices() {
        let card = inlineSample + "\r\n"
        let pieces = [0, 1, 2, 18, 18, 30, 40, card.count - 2, card.count]
        let parts = zip(pieces, pieces.dropFirst()).map { start, end in
            textPart(String(card.dropFirst(start).prefix(end - start)))
        }
        let original = Array(Array(repeating: parts, count: 128).joined())
        XCTAssertEqual(original.count, 1_024)
        let rendered = MarkdownBlock.assistantDisplayParts(["content": .array(original)])
        XCTAssertEqual(rendered.count, original.count)
        for (i, part) in rendered.enumerated() {
            XCTAssertEqual(part, i.isMultiple(of: parts.count) ? textPart(card) : .null)
        }
        let beyond = original + [textPart("尾声")]
        XCTAssertEqual(MarkdownBlock.assistantDisplayParts(["content": .array(beyond)]), beyond)
    }

    func testEveryValidCardSurvivesInLongReplies() {
        let card = inlineSample
        let source = String(repeating: card + "\n", count: 128)
        let blocks = MarkdownBlock.parse(source)
        XCTAssertEqual(blocks.count, 128)
        for (index, block) in blocks.enumerated() {
            guard case .intelligentLayout(let code, true, let atEnd, let ordinal) = block,
                  ordinal == index, case .ready(_, let summary) = IntelligentLayout.presentation(
                    code, closed: true, endsAtEOF: atEnd, ordinal: ordinal, streaming: false
                  ) else { return XCTFail("Missing card \(index)") }
            XCTAssertEqual(summary, "2 件共 10 元")
        }
        XCTAssertEqual(MarkdownBlock.replacingIntelligentLayouts(in: source),
                       String(repeating: "2 件共 10 元\n", count: 128))
    }

}
