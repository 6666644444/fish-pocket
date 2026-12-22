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
    func testSelectionDismissalDoesNotObserveTheEditMenuOverlay() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let timeline = UIScrollView(frame: window.bounds)
        let overlay = UIView(frame: window.bounds)
        let row = UIScrollView(frame: timeline.bounds)
        let text = UITextView(frame: row.bounds)
        window.addSubview(timeline)
        timeline.addSubview(row)
        row.addSubview(text)
        // The expanded menu can be over the row in the same window without
        // belonging to the conversation's scroll view.
        window.addSubview(overlay)
        text.text = "一段正文"
        text.selectedRange = NSRange(location: 1, length: 1)
        let selection = ActiveTextSelectionCoordinator()
        selection.didSelect(in: text)
        let taps = try XCTUnwrap(timeline.gestureRecognizers?.filter { $0.delegate === selection })
        XCTAssertEqual(taps.count, 1)
        let tap = try XCTUnwrap(taps.first as? UITapGestureRecognizer)
        XCTAssertTrue(text.isDescendant(of: timeline))
        XCTAssertFalse(overlay.isDescendant(of: timeline))
        XCTAssertFalse(window.gestureRecognizers?.contains { $0.delegate === selection } == true)
        XCTAssertFalse(tap.cancelsTouchesInView)
        selection.clearSelection(in: text)
        XCTAssertNil(tap.view)
        XCTAssertEqual(text.selectedRange.length, 0)
    }

    @MainActor
    func testExpandedBotMenuDeliversEachActionOnce() throws {
        let reply = "前文、选中文字和后文"
        let part = "选中文字"
        let range = (reply as NSString).range(of: part)
        let name = UUID().uuidString
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(name).appendingPathExtension("md")
        defer { try? FileManager.default.removeItem(at: file) }
        var copies: [String] = []
        var quotes: [String] = []
        var shares: [[Any]] = []
        var usage = 0
        let context = MessageMenuContext(
            fullText: reply, allowSelectAll: false, quote: { quotes.append($0) },
            shareText: reply, saveMarkdown: .init(name: name, text: "**正文**"),
            usage: .init(timeLabel: "12:35", label: "Usage", open: { usage += 1 })
        )
        let message = InlineSelectableTextView(
            attributedText: NSAttributedString(string: reply), signature: name, menuContext: context
        )
        let coordinator = message.makeCoordinator()
        let view = message.makeTextView(coordinator: coordinator)
        view.writeSelection = { copies.append($0) }
        coordinator.shareItems = { [weak view] items, anchor in
            XCTAssertTrue(anchor === view)
            shares.append(items)
        }
        let selection = ActiveTextSelectionCoordinator.shared
        defer { selection.clearSelection(in: view) }
        for title in [String(localized: "复制"), String(localized: "引用"), String(localized: "分享"),
                      String(localized: "存为 Markdown 文件"), "Usage"] {
            view.selectedRange = range
            selection.didSelect(in: view)
            let menu = try XCTUnwrap(coordinator.textView(view, editMenuForTextIn: range, suggestedActions: []))
            let actions = menu.children.compactMap { $0 as? UIMenu }.flatMap { $0.children }.compactMap { $0 as? UIAction }
            let action = try XCTUnwrap(actions.first { $0.title == title })
            XCTAssertFalse(action.attributes.contains(.disabled))
            UIControl().sendAction(action)
            XCTAssertEqual(view.selectedRange.length, 0)
        }
        XCTAssertEqual(copies, [part])
        XCTAssertEqual(quotes, [part])
        XCTAssertEqual(shares.count, 2)
        XCTAssertEqual(shares.first?.first as? String, reply)
        XCTAssertEqual(shares.last?.first as? URL, file)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "**正文**")
        XCTAssertEqual(usage, 1)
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
