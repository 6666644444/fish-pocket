import UIKit
import XCTest
@testable import DshIOS

final class ChatTextLayoutTests: XCTestCase {
    @MainActor
    func testOutsideTapCanDismissButTextControlsAndHandleMarginCannot() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 80)
        let outside = CGPoint(x: 240, y: 100)
        let textView = UITextView()
        let inner = UIView()
        textView.addSubview(inner)
        let handle = CGRect(x: 80, y: 70, width: 2, height: 10)
        XCTAssertTrue(ActiveTextSelectionCoordinator.shouldDismiss(at: outside, bounds: bounds, hitsNear: [handle], hit: UIView()))
        XCTAssertFalse(ActiveTextSelectionCoordinator.shouldDismiss(at: outside, bounds: bounds, hitsNear: [], hit: inner))
        XCTAssertFalse(ActiveTextSelectionCoordinator.shouldDismiss(at: outside, bounds: bounds, hitsNear: [], hit: UIButton()))
        XCTAssertFalse(ActiveTextSelectionCoordinator.shouldDismiss(
            at: CGPoint(x: 80, y: 88), bounds: bounds, hitsNear: [handle], hit: UIView()
        ))
        XCTAssertTrue(ActiveTextSelectionCoordinator.shouldDismiss(
            at: CGPoint(x: 160, y: 88), bounds: bounds, hitsNear: [handle], hit: UIView()
        ))
    }

    @MainActor
    func testDismissalFromAnOldCellDoesNotStealTheCurrentSelection() {
        let selection = ActiveTextSelectionCoordinator()
        let first = UITextView()
        let second = UITextView()
        first.text = "第一条"
        second.text = "第二条"
        first.selectedRange = NSRange(location: 0, length: 1)
        second.selectedRange = NSRange(location: 0, length: 1)
        selection.didSelect(in: first)
        selection.didSelect(in: second)
        selection.clearSelection(in: first)
        XCTAssertEqual(second.selectedRange.length, 1)
        selection.clearSelection(in: second)
        XCTAssertEqual(second.selectedRange.length, 0)
    }

    @MainActor
    func testCompletedChineseReplyLaysOutItsFirstLineAndReflowsAtNarrowWidth() throws {
        let opening = "凌晨一点，你这会儿还没睡吗？"
        let blocks = MarkdownBlock.parse(opening + "\n\n正文继续显示，并在窗口变窄时正常换行。")
        let body = SelectableMarkdownBuilder.build(
            blocks: blocks, dark: false, linksFiles: false, fileMentions: [:], isRemote: false
        )
        XCTAssertTrue(body.string.hasPrefix(opening))
        let message = InlineSelectableTextView(
            attributedText: body, signature: "reply", menuContext: MessageMenuContext()
        )
        let coordinator = message.makeCoordinator()
        let view = message.makeTextView(coordinator: coordinator)
        XCTAssertNotNil(view.textLayoutManager)
        XCTAssertNil(message.fittedSize(width: nil, view: view, coordinator: coordinator))
        XCTAssertNil(message.fittedSize(width: 0, view: view, coordinator: coordinator))
        let wide = try XCTUnwrap(message.fittedSize(width: 340, view: view, coordinator: coordinator))
        let narrow = try XCTUnwrap(message.fittedSize(width: 145, view: view, coordinator: coordinator))
        XCTAssertGreaterThan(narrow.height, wide.height)

        view.frame.size = narrow
        view.layoutIfNeeded()
        let start = view.beginningOfDocument
        let next = try XCTUnwrap(view.position(from: start, offset: 1))
        let range = try XCTUnwrap(view.textRange(from: start, to: next))
        let firstLine = view.firstRect(for: range)
        XCTAssertFalse(firstLine.isNull)
        XCTAssertGreaterThan(firstLine.height, 0)
        XCTAssertGreaterThanOrEqual(firstLine.minY, view.bounds.minY)
        XCTAssertLessThanOrEqual(firstLine.maxY, view.bounds.maxY)
    }
}
