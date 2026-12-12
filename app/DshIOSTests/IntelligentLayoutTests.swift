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
}
