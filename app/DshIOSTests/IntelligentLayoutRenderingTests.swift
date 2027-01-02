import XCTest
@testable import DshIOS

final class IntelligentLayoutRenderingTests: XCTestCase {
    func testInlineCardsUsePreloadAndReleaseMargins() {
        func sample(_ y: CGFloat, size: CGFloat = 100, height: CGFloat = 400) -> InlineCardProximity {
            InlineCardProximity(frame: CGRect(x: 0, y: y, width: 320, height: size), top: 100, viewport: height)
        }
        XCTAssertEqual(sample(900, height: 0), .keep)
        XCTAssertEqual(sample(200, size: 0), .keep)
        XCTAssertEqual(sample(100, height: .nan), .keep)
        XCTAssertEqual(sample(-3_000, size: 5_000), .load) // Both edges outside, middle visible.
        XCTAssertEqual(sample(300), .load)
        XCTAssertEqual(sample(-300), .load)
        XCTAssertEqual(sample(-301), .keep)
        XCTAssertEqual(sample(-600), .keep)
        XCTAssertEqual(sample(-601), .release)
        XCTAssertEqual(sample(800), .load)
        XCTAssertEqual(sample(801), .keep)
        XCTAssertEqual(sample(1_100), .keep)
        XCTAssertEqual(sample(1_101), .release)
        XCTAssertEqual(sample(1_101, height: 800), .load)
        let cards = (0..<1_000).map { sample(CGFloat($0 * 200)) }
        XCTAssertEqual(cards.filter { $0 == .load }.count, 5)
        XCTAssertEqual(cards.last, .release)
    }

    func testLegacyResourceBoundsAndNegativeChartBaselines() throws {
        XCTAssertEqual(LegacyLayout.chartYDomain(lower: nil, upper: nil, values: [3, 7]), 0...7)
        XCTAssertEqual(LegacyLayout.chartYDomain(lower: nil, upper: nil, values: [-7, -3]), -7...0)
        XCTAssertEqual(LegacyLayout.chartYDomain(lower: nil, upper: nil, values: [-7, 3]), -7...3)
        let huge = LegacyLayout.chartYDomain(lower: -.greatestFiniteMagnitude, upper: .greatestFiniteMagnitude, values: [])
        XCTAssertTrue((huge.upperBound - huge.lowerBound).isFinite)
        let objects = Array(repeating: "{}", count: 1_000).joined(separator: ",")
        let grid = #"{"componentName":"TinyGrid","props":{"columns":[\#(objects)],"data":[\#(objects)]}}"#
        XCTAssertNil(LegacyLayout.parse(grid))
        XCTAssertNotNil(LegacyLayout.parse(#"{"componentName":"TinyGrid","props":{"columns":[{"field":"v"}],"data":[{"v":1}]}}"#))
        let many = Array(repeating: #"{"componentName":"Text"}"#, count: 257).joined(separator: ",")
        XCTAssertNil(LegacyLayout.parse(#"{"componentName":"Page","children":[\#(many)]}"#))
    }

    func testLegacyChartFallbackPreservesSourceAndPageBudget() {
        func rows(_ count: Int, value: Int) -> String {
            (0..<count).map { #"{"x":"\#($0)","y":\#(value)}"# }.joined(separator: ",")
        }
        let limit = #"{"componentName":"TinyChartBar","props":{"data":[\#(rows(512, value: 1))]}}"#
        XCTAssertNotNil(LegacyLayout.parse(limit))
        let excessive = #"{"componentName":"TinyHuichartsLine","props":{"options":{"data":[\#(rows(513, value: 1))]}}}"#
        let fence = ["```schemaJson", excessive, "```"].joined(separator: "\n")
        guard case .code("schemaJson", let source)? = MarkdownBlock.parse(fence).first else {
            return XCTFail("Expected a legacy code fence")
        }
        XCTAssertEqual(source, excessive)
        XCTAssertNil(LegacyLayout.parse(source), "MarkdownView must retain the original expandable, copyable code")

        let wide = (0..<25).map { #"{"k\#($0)":"text"}"# }.joined(separator: ",")
        XCTAssertNil(LegacyLayout.parse(#"{"componentName":"TinyChartPie","props":{"data":[\#(wide)]}}"#))
        let fallback = #"{"componentName":"TinyHuichartsRing","props":{"data":[\#(rows(512, value: -1))]}}"#
        XCTAssertNotNil(LegacyLayout.parse(fallback), "A bounded invalid chart keeps its data grid")
        func page(_ chart: String, _ count: Int) -> String {
            let children = Array(repeating: chart, count: count).joined(separator: ",")
            return #"{"componentName":"Page","children":[\#(children)]}"#
        }
        XCTAssertNotNil(LegacyLayout.parse(page(fallback, 3)))
        XCTAssertLessThan(page(fallback, 4).utf8.count, 128 * 1024)
        XCTAssertNil(LegacyLayout.parse(page(fallback, 4)), "Each 512-row fallback also costs two header cells")
        XCTAssertNotNil(LegacyLayout.parse(page(limit, 8)), "4096 chart marks fit exactly")
        XCTAssertLessThan(page(limit, 9).utf8.count, 128 * 1024)
        XCTAssertNil(LegacyLayout.parse(page(limit, 9)))
    }

    func testLegacyLineAndAreaDomainsPreserveSmallChanges() {
        for kind in ["TinyHuichartsLine", "TinyChartArea"] {
            XCTAssertEqual(LegacyLayout.chartYDomain(lower: nil, upper: nil, values: [10000, 10001], kind: kind), 10000...10001)
            XCTAssertEqual(LegacyLayout.chartYDomain(lower: nil, upper: nil, values: [-10001, -10000], kind: kind), -10001 ... -10000)
            XCTAssertEqual(LegacyLayout.chartYDomain(lower: 0, upper: 20000, values: [10000, 10001], kind: kind), 0...20000)
        }
        XCTAssertEqual(LegacyLayout.chartYDomain(lower: nil, upper: nil, values: [10000, 10001], kind: "TinyChartBar"), 0...10001)
        XCTAssertEqual(LegacyLayout.chartYDomain(lower: nil, upper: nil, values: [-10, -9], kind: "TinyHuichartsBar"), -10...0)
    }

    func testBottomFollowHandlesKeyboardWithoutPullingReadersBack() {
        let bottom = TimelineViewport(contentHeight: 1000, viewportHeight: 700, bottomInset: 0, nearBottom: true)
        let keyboard = TimelineViewport(contentHeight: 1000, viewportHeight: 400, bottomInset: 0, nearBottom: false)
        let inset = TimelineViewport(contentHeight: 1000, viewportHeight: 700, bottomInset: 300, nearBottom: false)
        let scroll = TimelineViewport(contentHeight: 1000, viewportHeight: 700, bottomInset: 0, nearBottom: false)
        let growth = TimelineViewport(contentHeight: 1100, viewportHeight: 700, bottomInset: 0, nearBottom: false)
        for next in [keyboard, inset] {
            XCTAssertEqual(next.action(from: bottom, atBottom: true, canFollow: true), .followViewport)
            XCTAssertEqual(next.action(from: bottom, atBottom: false, canFollow: true), .trackPosition)
            XCTAssertEqual(next.action(from: bottom, atBottom: true, canFollow: false), .trackPosition)
        }
        XCTAssertEqual(scroll.action(from: bottom, atBottom: true, canFollow: true), .trackPosition)
        XCTAssertEqual(growth.action(from: bottom, atBottom: true, canFollow: true), .followContent)
        XCTAssertEqual(growth.action(from: scroll, atBottom: true, canFollow: true), .trackPosition)
    }
}
