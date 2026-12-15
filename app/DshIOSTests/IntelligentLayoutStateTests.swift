import SwiftUI
import XCTest
@testable import DshIOS

final class IntelligentLayoutStateTests: XCTestCase {
    private let sample: JSON = [
        "type": "stack", "title": "私密标签",
        "children": [
            ["type": "row", "children": [
                ["type": "slider", "id": "volume", "label": "数量", "min": 1, "max": 100, "step": 1, "value": 2],
                ["type": "toggle", "id": "enabled", "label": "启用"],
            ]],
            ["type": "number", "id": "price", "label": "单价", "min": 0, "max": 50, "step": 0.5],
            ["type": "choice", "id": "mode", "label": "类型", "options": [
                ["label": "常规", "value": "regular"], ["label": "其他", "value": "special"],
            ]],
            ["type": "metric", "label": "合计", "value": ["=": "volume * price"]],
        ],
    ]
    private let edited: [String: JSON] = ["volume": 4, "enabled": true, "price": 7.5, "mode": "special"]

    @MainActor
    func testShareSummaryMasksDecodedCredential() throws {
        let code = #"{"version":1,"fallback":"示例 sk-\u0031abcdefghijabcdefghijabcdefghij","root":{"type":"text","text":"示例"}}"#
        XCTAssertNil(SecretMask.masked(code))
        let summary = try XCTUnwrap(MarkdownView.layoutShareSummary(code))
        XCTAssertTrue(summary.contains("•"))
        XCTAssertFalse(summary.contains("abcdefghij"))
    }

    @MainActor
    func testSelectableLinksRespectScopeAndSameCountMapping() throws {
        let input = "文档 `report.txt`"
        let bucket = "forced-same-bucket-" + UUID().uuidString
        let a = FileLinkScope(sessionId: "scopeA", root: "A")
        let b = FileLinkScope(sessionId: "scopeB", root: "B")
        @MainActor func build(_ scope: FileLinkScope, _ paths: [String], linksFiles: Bool = true) -> SelectableMarkdownBuilder.BuiltResult {
            SelectableMarkdownBuilder.buildCached(
                cacheKey: bucket,
                source: input,
                blocks: MarkdownBlock.parse(input), dark: false,
                linksFiles: linksFiles, fileMentions: FileMentions.make(paths), scope: scope
            )
        }
        @MainActor func check(_ value: SelectableMarkdownBuilder.BuiltResult, _ path: String?, line: UInt = #line) throws {
            let s = value.attributed
            let r = (s.string as NSString).range(of: "report.txt")
            XCTAssertNotEqual(r.location, NSNotFound, line: line)
            guard r.location != NSNotFound else { return }
            let raw = s.attribute(.link, at: r.location, effectiveRange: nil)
            if let path {
                let url = try XCTUnwrap(raw as? URL, line: line)
                XCTAssertEqual(url, LinkTarget.fileURL(path), line: line)
            } else {
                XCTAssertNil(raw, line: line)
            }
        }
        let first = build(a, ["A/report.txt"])
        try check(first, "A/report.txt")
        let second = build(b, ["B/report.txt"])
        try check(second, "B/report.txt")
        try check(build(a, ["A/report.txt"]), "A/report.txt")
        try check(build(a, ["C/report.txt"]), "C/report.txt")
        try check(build(a, ["A/budget.txt"]), nil)
        try check(build(b, ["B/report.txt"], linksFiles: false), nil)
        try check(build(a, ["A/report.txt", "B/report.txt"]), nil)
        try check(build(a, []), nil)
        XCTAssertNotEqual(first.inputs, second.inputs)
        // The same source and path can be interpreted by a different session/device.
        let samePathAnotherScope = build(b, ["A/report.txt"])
        XCTAssertNotEqual(first.inputs, samePathAnotherScope.inputs)
        try check(samePathAnotherScope, "A/report.txt")
        try check(first, "A/report.txt")
    }

    @MainActor
    func testBotMenuTextMasksOnlyDecodedCardFallback() {
        let code = #"{"version":1,"fallback":"示例 sk-\u0031abcdefghijabcdefghijabcdefghij","root":{"type":"text","text":"示例"}}"#
        let source = ["开头", "```firefly-view", code, "```", "结尾"].joined(separator: "\n")
        XCTAssertNil(SecretMask.masked(source))
        let actual = AssistantTurnView.readableMenuText(source)
        XCTAssertEqual(actual, ["开头", MarkdownView.layoutShareSummary(code), "结尾"].compactMap { $0 }.joined(separator: "\n"))
        XCTAssertTrue(actual.contains("•"))
        XCTAssertFalse(actual.contains("abcdefghij"))
        XCTAssertEqual(AssistantTurnView.readableMenuText("普通回复"), "普通回复")
        XCTAssertTrue(source.contains("\\u0031")) // Export source remains separate and unmodified.
    }

    func testTimelineSplitCardUsesOriginalIndicesOnlyWithinOneMessage() throws {
        let code = #"{"version":1,"fallback":"2 件共 10 元","root":{"type":"stack","children":[{"type":"slider","id":"n","label":"件数","min":1,"max":10,"step":1,"value":2},{"type":"metric","label":"合计（元）","value":{"=":"n*5"}}]}}"#
        let first = "```firefly-view\n" + String(code.prefix(51))
        let last = String(code.dropFirst(51)) + "\n```"
        let source = first + last
        func packet(_ seq: JSON, _ parts: [String]) -> JSON {
            let contents: [JSON] = parts.map { ["type": "text", "text": .string($0)] }
            let replay: [JSON] = parts.map { _ in ["type": "text"] }
            let source: JSON = ["kind": "model", "replayState": ["blocks": .array(replay)]]
            return ["seq": seq, "type": "assistant/message", "data": ["turn": 1,
                "message": ["role": "assistant", "source": source, "content": .array(contents)]]]
        }
        let begin: JSON = ["type": "turn/start", "seq": 1, "data": ["turn": 1]]
        let end: JSON = ["type": "turn/end", "seq": 4, "data": ["turn": 1, "reason": ["kind": "completed"]]]
        let answer = packet(2, ["before\n", first, last, "\nafter"])
        var live = TimelineBuilder()
        live.apply(begin)
        live.apply(answer)
        XCTAssertEqual(live.turnInfo[1]?.inlineLayoutComplete, false)
        live.apply(end)
        XCTAssertEqual(live.turnInfo[1]?.inlineLayoutComplete, true)
        XCTAssertEqual(live.turnInfo[1]?.closingText, "before\n" + source + "\nafter")
        guard case .assistant(_, let blocks, _, let time)? = live.items.first else { return XCTFail("Missing answer") }
        XCTAssertNotNil(time)
        XCTAssertEqual(blocks.map(\.id), ["2-0", "2-1", "2-3"])
        guard blocks.count == 3, case .text(_, let text) = blocks[1],
              case .intelligentLayout(let body, true, _, _)? = MarkdownBlock.parse(text).first else {
            return XCTFail("The durable assistant block must contain one closed card")
        }
        XCTAssertNotNil(IntelligentLayout.cachedDecode(body)?.root)
        var history = TimelineBuilder()
        for event in [begin, answer, end] { history.apply(event) }
        XCTAssertEqual(history.items, live.items)
        XCTAssertEqual(history.turnInfo, live.turnInfo)

        var separate = TimelineBuilder()
        for event in [begin, packet(2, [first]), packet(3, [last]), end] { separate.apply(event) }
        guard case .assistant(_, let unjoined, _, _)? = separate.items.first else { return XCTFail("Missing answer") }
        XCTAssertEqual(unjoined, [.text(id: "2-0", text: first), .text(id: "3-0", text: last)])
    }

    func testTimelineOnlyCompletedTurnsEnableInlineControls() {
        let variants: [(JSON, JSON, Bool)] = [
            (["kind": "completed"], .null, true),
            (["kind": "completed"], "completed", true),
            ("completed", .null, true), // Legacy explicit reason spelling.
            (.null, .null, false),
            (.null, "completed", false),
            (.null, "failed", false),
            (["kind": "completed"], "failed", false),
            (["kind": "completed"], "unknown", false),
            (["kind": "completed"], ["kind": "completed"], false),
            (["kind": "aborted"], "completed", false),
            (["kind": "aborted"], .null, false),
            (["kind": "interrupted"], .null, false),
            (["kind": "error"], .null, false),
            (["kind": "max-tokens"], .null, false),
            (["kind": "blocked"], .null, false),
            ("cancelled", .null, false),
            (.null, "cancelled", false),
            (["kind": "completed"], "cancelled", false),
        ]
        for (reason, outcome, expected) in variants {
            var timeline = TimelineBuilder()
            timeline.apply(["type": "turn/start", "seq": 1, "data": ["turn": 1]])
            XCTAssertEqual(timeline.turnInfo[1]?.inlineLayoutComplete, false)
            timeline.apply(["type": "turn/end", "seq": 2, "data": ["turn": 1, "reason": reason, "outcome": outcome]])
            XCTAssertEqual(timeline.turnInfo[1]?.inlineLayoutComplete, expected)
        }
    }

    @MainActor
    func testRestoreIsBoundToConversationBlockAndRootAndDoesNotSerializeStrings() throws {
        let domain = "layout-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let id = "private-session:42:block:2"
        let model = IntelligentLayoutState(root: sample, stateKey: id, defaults: defaults)
        let original = model.inputs
        XCTAssertEqual(original, ["volume": 2, "enabled": false, "price": 0, "mode": "regular"])
        XCTAssertFalse(model.modified)
        XCTAssertNil(defaults.data(forKey: IntelligentLayoutState.storageKey))
        model.edit(edited)
        model.flush()
        let raw = try XCTUnwrap(defaults.data(forKey: IntelligentLayoutState.storageKey))
        let document = String(decoding: raw, as: UTF8.self)
        for secret in [id, "私密标签", "special", "enabled", "volume", "price", "mode"] {
            XCTAssertFalse(document.contains(secret))
        }
        let restored = IntelligentLayoutState(root: sample, stateKey: id, defaults: defaults)
        XCTAssertEqual(restored.inputs, edited)
        let scope = ViewFormula.Scope(inputs: restored.inputs, lets: .null)
        XCTAssertEqual(BotViewBody.number(sample["children"][3]["value"], scope), 30)
        for key in ["another-session:42:block:2", "private-session:42:block:3", "", nil] as [String?] {
            XCTAssertEqual(IntelligentLayoutState(root: sample, stateKey: key, defaults: defaults).inputs, original)
        }
        var replaced = sample.object
        replaced["title"] = "重新生成"
        XCTAssertEqual(IntelligentLayoutState(root: .object(replaced), stateKey: id, defaults: defaults).inputs, original)
        restored.reset()
        XCTAssertEqual(restored.inputs, original)
        XCTAssertNil(defaults.data(forKey: IntelligentLayoutState.storageKey))
    }

    @MainActor
    func testTransientBadInputsAndUnreadableStorageFailClosed() throws {
        let domain = "layout-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let transient = IntelligentLayoutState(root: sample, stateKey: nil, defaults: defaults)
        transient.edit(edited)
        transient.flush()
        XCTAssertNil(defaults.data(forKey: IntelligentLayoutState.storageKey))
        defaults.set(Data("invalid".utf8), forKey: IntelligentLayoutState.storageKey)
        let model = IntelligentLayoutState(root: sample, stateKey: "stable", defaults: defaults)
        XCTAssertFalse(model.modified)
        for (key, value) in [("mode", JSON.string("arbitrary")), ("volume", .number(400)), ("price", .number(.nan)), ("other", .bool(true))] {
            var bad = edited
            bad[key] = value
            model.edit(bad)
            XCTAssertFalse(model.modified)
        }
        model.edit(edited)
        model.flush()
        var records = try JSONDecoder().decode([JSON].self, from: XCTUnwrap(defaults.data(forKey: IntelligentLayoutState.storageKey)))
        var broken = try XCTUnwrap(records.first).object
        broken["positions"] = [4, 1, 7.5, 200]
        records[0] = .object(broken)
        defaults.set(try JSONEncoder().encode(records), forKey: IntelligentLayoutState.storageKey)
        let restored = IntelligentLayoutState(root: sample, stateKey: "stable", defaults: defaults)
        XCTAssertFalse(restored.modified, "No partial restoration on a damaged choice")
    }

    @MainActor
    func testBoundedHistoryEvictsOldestSavedCard() throws {
        let domain = "layout-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        for i in 0...IntelligentLayoutState.capacity {
            let model = IntelligentLayoutState(root: sample, stateKey: String(i), defaults: defaults)
            model.edit(edited)
            model.flush()
        }
        XCTAssertFalse(IntelligentLayoutState(root: sample, stateKey: "0", defaults: defaults).modified)
        XCTAssertTrue(IntelligentLayoutState(root: sample, stateKey: String(IntelligentLayoutState.capacity), defaults: defaults).modified)
    }

    @MainActor
    func testCanvasAndCardLayoutAtCompactWidthInBothAppearances() throws {
        let json = #"{"version":1,"fallback":"进度示意","root":{"type":"diagram","summary":"两端以线段连接","animate":true,"shapes":[{"kind":"line","x":0.1,"y":0.5,"x2":0.9,"y2":0.5},{"kind":"circle","x":0.1,"y":0.5,"radius":0.05},{"kind":"rect","x":0.85,"y":0.45,"width":0.1,"height":0.1,"tone":"good"}]}}"#
        let diagram = try XCTUnwrap(IntelligentLayout.decode(json)?.root)
        for root in [diagram, sample] {
            for scheme in [ColorScheme.light, .dark] {
                let content = IntelligentLayoutCard(root: root, stateKey: nil)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, .accessibility1)
                let host = UIHostingController(rootView: content)
                let fitting = host.sizeThatFits(in: CGSize(width: 320, height: 4000))
                XCTAssertTrue(fitting.height.isFinite && fitting.height > 60 && fitting.height < 4000)
                XCTAssertTrue(fitting.width.isFinite && fitting.width > 0 && fitting.width <= 321)

                // Keep actual SwiftUI renderings as evidence, not mockups. ImageRenderer does
                // not render every UIKit-backed control, so snapshot only the static Canvas.
                if root == diagram {
                    var still = diagram.object
                    still["animate"] = false
                    let preview = IntelligentLayoutCard(root: .object(still), stateKey: nil)
                        .padding(12)
                        .frame(width: 320)
                        .background(Palette.background)
                        .environment(\.colorScheme, scheme)
                        .environment(\.dynamicTypeSize, .accessibility1)
                    let renderer = ImageRenderer(content: preview)
                    renderer.scale = 2
                    let image = try XCTUnwrap(renderer.uiImage)
                    let attachment = XCTAttachment(image: image)
                    attachment.name = scheme == .dark ? "Firefly-Canvas-Dark" : "Firefly-Canvas-Light"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }
}
