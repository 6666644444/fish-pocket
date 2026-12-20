import UIKit
import XCTest
@testable import DshIOS

final class MarkdownReadingStyleTests: XCTestCase {
    @MainActor
    func testKeyboardCopyRestoresAdjacentFormulasAndKeepsSelection() {
        let source = #"前\(x\)\(x\)后"#
        let rendered = SelectableMarkdownBuilder.build(
            blocks: [.paragraph(source)], dark: false, linksFiles: false, fileMentions: [:], isRemote: false
        )
        let view = InlineSelectableTextView.SizingTextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = true
        view.attributedText = rendered
        var copied: [String] = []
        view.writeSelection = { copied.append($0) }
        let range = NSRange(location: 1, length: 2)
        view.selectedRange = range
        view.copy(nil)
        XCTAssertEqual(copied, [#"\(x\)\(x\)"#])
        XCTAssertEqual(view.selectedRange, range)
        view.selectedRange = NSRange(location: 0, length: rendered.length)
        view.copy(nil)
        XCTAssertEqual(copied.last, source)
    }

    func testMarkersKeepExplicitNumbersAndIndentedWrappedTextAligned() {
        let style = MarkdownReadingStyle(dynamicTypeSize: .large)
        let items = [
            MarkdownBlock.Item(text: "九", indent: 0, checked: nil, number: 9),
            MarkdownBlock.Item(text: "十", indent: 0, checked: nil, number: 10),
            MarkdownBlock.Item(text: "子项", indent: 1, checked: nil, number: nil),
            MarkdownBlock.Item(text: "已完成", indent: 2, checked: true, number: nil),
        ]
        let markers = style.markers(for: items)
        XCTAssertEqual(markers.map(\.text), ["9.", "10.", "◦", "☑︎"])
        XCTAssertEqual(markers[1].content, markers[0].content)
        XCTAssertGreaterThan(markers[2].content, markers[1].content)
        XCTAssertGreaterThan(markers[3].content, markers[2].content)

        // A wide number can occur below the root too. Returning to a shallower
        // level must restore its alignment, even with accessibility text.
        let nested = [
            MarkdownBlock.Item(text: "起点", indent: 0, checked: nil, number: nil),
            MarkdownBlock.Item(text: "编号", indent: 1, checked: nil, number: 1000),
            MarkdownBlock.Item(text: "说明", indent: 2, checked: nil, number: nil),
            MarkdownBlock.Item(text: "细节", indent: 3, checked: false, number: nil),
            MarkdownBlock.Item(text: "同级", indent: 1, checked: nil, number: 1),
            MarkdownBlock.Item(text: "返回", indent: 0, checked: nil, number: nil),
        ]
        for readingStyle in [style, MarkdownReadingStyle(dynamicTypeSize: .accessibility3, boldText: true)] {
            let columns = readingStyle.markers(for: nested).map(\.content)
            XCTAssertGreaterThan(columns[1], columns[0])
            XCTAssertGreaterThan(columns[2], columns[1])
            XCTAssertGreaterThan(columns[3], columns[2])
            XCTAssertEqual(columns[4], columns[1])
            XCTAssertEqual(columns[5], columns[0])
        }
    }

    func testHeadingHierarchyFollowsDynamicTypeWithoutFlatteningBody() {
        let style = MarkdownReadingStyle(dynamicTypeSize: .accessibility3)
        XCTAssertGreaterThan(style.heading(1).pointSize, style.body.pointSize)
        XCTAssertGreaterThan(style.heading(2).pointSize, style.heading(3).pointSize)
        XCTAssertGreaterThan(style.body.pointSize, UIFont.preferredFont(forTextStyle: .body).pointSize)
        XCTAssertLessThanOrEqual(style.lineSpacing, 5 * 1.55)
    }

    @MainActor
    func testSelectableBuilderMarksHeadingAndQuoteSemantics() {
        let blocks: [MarkdownBlock] = [
            .heading(2, "标题"),
            .quote("引用内容"),
            .paragraph("正文"),
        ]
        let result = SelectableMarkdownBuilder.buildCached(
            cacheKey: "reading-style-\(UUID().uuidString)",
            source: "# fixture",
            blocks: blocks,
            dark: false,
            linksFiles: false,
            fileMentions: [:],
            scope: nil,
            style: MarkdownReadingStyle(dynamicTypeSize: .large)
        )
        XCTAssertEqual(result.attributed.attribute(.accessibilityTextHeadingLevel, at: 0, effectiveRange: nil) as? NSNumber, 2)
        XCTAssertEqual(result.quoteRanges.count, 1)
        XCTAssertTrue(result.attributed.string.contains("引用内容"))
        XCTAssertFalse(result.attributed.string.contains("▎"))
    }

    @MainActor
    func testSelectionSanitizesListTabAndMathAttachmentPlaceholders() throws {
        let value = NSAttributedString(string: "•\t项目\u{FFFC}")
        let result = SelectableMarkdownBuilder.readableSelection(
            in: value,
            range: NSRange(location: 0, length: value.length)
        )
        XCTAssertEqual(result, "• 项目")

        let source = #"前\(x\)\(x\)后"#
        let rendered = SelectableMarkdownBuilder.build(
            blocks: [.paragraph(source)], dark: false, linksFiles: false, fileMentions: [:], isRemote: false
        )
        XCTAssertEqual(rendered.string, "前\u{FFFC}\u{FFFC}后")
        XCTAssertEqual(SelectableMarkdownBuilder.readableSelection(
            in: rendered, range: NSRange(location: 0, length: rendered.length)
        ), source)
        for position in [1, 2] {
            let attachment = try XCTUnwrap(rendered.attribute(.attachment, at: position, effectiveRange: nil) as? NSTextAttachment)
            XCTAssertEqual(attachment.accessibilityLabel, "x")
            XCTAssertEqual(SelectableMarkdownBuilder.readableSelection(
                in: rendered, range: NSRange(location: position, length: 1)
            ), #"\(x\)"#)
        }
    }
}
