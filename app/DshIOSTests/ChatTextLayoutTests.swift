import UIKit
import XCTest
@testable import DshIOS

final class ChatTextLayoutTests: XCTestCase {
    @MainActor
    func testLongComposerRevealsTheCaretAndKeepsItsSelection() throws {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let previousWindow = scene?.keyWindow
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }

        let input = InputTextView()
        let font = UIFont.systemFont(ofSize: 17)
        input.font = font
        input.textContainerInset = .zero
        input.text = "first"
        XCTAssertEqual(input.fittedSize(width: 190)?.height, ceil(font.lineHeight))
        let padding = InputTextView.composerVerticalInset
        input.textContainerInset = UIEdgeInsets(top: padding, left: 0, bottom: padding, right: 0)
        XCTAssertEqual(input.fittedSize(width: 190)?.height, ceil(font.lineHeight + 2 * padding))
        input.text = String(repeating: "要查看很多行草稿。\n", count: 30) + "正在编辑"
        input.frame.size = try XCTUnwrap(input.fittedSize(width: 190))
        XCTAssertEqual(input.frame.height, ceil(font.lineHeight * 5 + 2 * padding))
        controller.view.addSubview(input)
        XCTAssertTrue(input.becomeFirstResponder())
        defer { input.resignFirstResponder() }
        input.layoutIfNeeded()

        for offset in [input.text.utf16.count, input.text.utf16.count / 2, 0] {
            let range = NSRange(location: offset, length: 0)
            input.selectedRange = range
            input.setContentOffset(offset == 0 ? CGPoint(x: 0, y: 150) : .zero, animated: false)
            input.keepCaretVisible()
            input.layoutIfNeeded()
            let position = try XCTUnwrap(input.selectedTextRange?.end)
            let caret = input.caretRect(for: position)
            XCTAssertEqual(input.selectedRange, range)
            XCTAssertGreaterThanOrEqual(caret.minY, input.bounds.minY - 1, "Caret at UTF-16 offset \(offset)")
            XCTAssertLessThanOrEqual(caret.maxY, input.bounds.maxY + 1, "Caret at UTF-16 offset \(offset)")
        }
    }

    @MainActor
    func testTimelineTapOnlyDismissesTheEditingSessionItStartedIn() async {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let previousWindow = scene?.keyWindow
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }

        let input = InputTextView()
        let delegate = EditingSessionDelegate()
        input.delegate = delegate
        input.frame = CGRect(x: 20, y: 20, width: 240, height: 44)
        controller.view.addSubview(input)
        XCTAssertTrue(input.becomeFirstResponder())
        dismissTappedTimelineKeyboard()
        XCTAssertTrue(input.resignFirstResponder())
        XCTAssertTrue(input.becomeFirstResponder())
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(input.isFirstResponder, "A delayed dismissal must not close a reopened composer.")

        dismissTappedTimelineKeyboard()
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(input.isFirstResponder, "An ordinary timeline tap still dismisses the keyboard.")
    }

    @MainActor
    private final class EditingSessionDelegate: NSObject, UITextViewDelegate {
        func textViewDidBeginEditing(_ textView: UITextView) {
            (textView as? InputTextView)?.didBeginEditing()
        }
    }

    @MainActor
    func testPrependingHistoryPreservesTheVisibleOffset() async {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        scroll.contentSize = CGSize(width: 320, height: 1000)
        scroll.contentOffset = CGPoint(x: 0, y: 132)
        let timeline = TimelineScroll.Box()
        timeline.scrollView = scroll
        timeline.preservePosition()

        scroll.contentSize.height += 270
        await withCheckedContinuation { (settled: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { settled.resume() }
        }

        XCTAssertEqual(scroll.contentOffset.y, 402, accuracy: 0.5)
    }

    @MainActor
    func testPrependingUsesVisibleRowInsteadOfUnrelatedGrowthBelowIt() async {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        scroll.contentSize = CGSize(width: 320, height: 1000)
        scroll.contentOffset = CGPoint(x: 0, y: 132)
        let visible = UIView(frame: CGRect(x: 0, y: 120, width: 320, height: 55))
        scroll.addSubview(visible)
        let timeline = TimelineScroll.Box()
        timeline.scrollView = scroll
        timeline.track(visible, id: "visible-row")
        timeline.preservePosition()

        visible.frame.origin.y += 270
        scroll.contentSize.height += 350 // 80 points of streamed or reflowed content below.
        await withCheckedContinuation { (settled: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { settled.resume() }
        }

        XCTAssertEqual(scroll.contentOffset.y, 402, accuracy: 0.5)
        XCTAssertEqual(visible.frame.minY - scroll.contentOffset.y, -12, accuracy: 0.5)
    }

    @MainActor
    func testPlainTapDismissesAwayFromSelectionHandles() {
        let handle = CGRect(x: 80, y: 70, width: 2, height: 10)
        XCTAssertTrue(ActiveTextSelectionCoordinator.shouldDismiss(at: CGPoint(x: 240, y: 100), handles: [handle]))
        XCTAssertTrue(ActiveTextSelectionCoordinator.shouldDismiss(at: CGPoint(x: 30, y: 30), handles: [handle]))
        XCTAssertTrue(ActiveTextSelectionCoordinator.shouldDismiss(at: .zero, handles: [.null]))
        XCTAssertFalse(ActiveTextSelectionCoordinator.shouldDismiss(
            at: CGPoint(x: 80, y: 88), handles: [handle]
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
