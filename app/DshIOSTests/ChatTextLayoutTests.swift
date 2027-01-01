import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import DshIOS

final class ChatTextLayoutTests: XCTestCase {
    @MainActor
    func testInlineQuestionEmphasisAndSafePlainQuizFallback() {
        let value = BotViewBody.emphasizedText("**问**：选出一个。\n**提示** [示例](https://example.org)")
        XCTAssertEqual(String(value.characters), "问：选出一个。\n提示 [示例](https://example.org)")
        XCTAssertEqual(value.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.count, 2)
        XCTAssertTrue(value.runs.allSatisfy { $0.link == nil })
        for plain in ["**未完", "****", "3 ** 4 ** 2", "第一行**\n**第二行"] {
            XCTAssertEqual(String(BotViewBody.emphasizedText(plain).characters), plain)
        }
        let quiz = "选择： A 甲； B 乙； C 丙； D 丁。答案：B。"
        let formatted = MarkdownView.readableQuizSummary(quiz)
        XCTAssertEqual(formatted, "选择：\nA 甲；\nB 乙；\nC 丙；\nD 丁。\n答案：B。")
        for plain in ["选择： A 甲； C 丙； B 乙", "等级：A 或 B", "说明：ABCD", formatted] {
            XCTAssertEqual(MarkdownView.readableQuizSummary(plain), plain)
        }
    }

    @MainActor
    func testTableReservesTallestCellAtItsFinalColumnWidth() {
        let layout = MarkdownTableLayout(columns: 3, widthLimit: 180, columnGap: 10, rowInset: 8, rows: 3)
        let widths: [CGFloat] = [40, 60, 32, 25, 80, 158, 35, 42, 150]
        let metrics = layout.measure { i, width in
            // Each long cell needs its own height after wrapping in column 3.
            let height: CGFloat = width == 158 && i == 5 ? 115 : width == 158 && i == 8 ? 92 : 22
            return CGSize(width: widths[i], height: height)
        }
        XCTAssertEqual(metrics.widths, [40, 80, 158])
        XCTAssertEqual(metrics.heights, [22, 115, 92])
        XCTAssertEqual(metrics.size, CGSize(width: 298, height: 263))
    }

    @MainActor
    func testStreamingChineseTableGrowsPerRowAndKeepsItsHeightOnCompletion() throws {
        let heading = "| 学科 | 时长 | 说明 |\n| --- | --- | --- |\n"
        let details = "阅读理解与写作分开进行，每组材料先通读再整理要点，核对原文后再检查答案。[资料链接](https://example.org/guide)"
        let short = "| 语文 | 90 分钟 | 略 |\n| 数学 | 90 分钟 | 略 |\n| 英语 | 90 分钟 | 略 |"
        let long = short.replacingOccurrences(of: "略", with: details)
        for scale in [DynamicTypeSize.large, .accessibility1] {
            @MainActor func table(_ lines: String, live: Bool) -> some View {
                MarkdownView(text: heading + lines, cached: !live, selectable: !live)
                    .dynamicTypeSize(scale)
                    .frame(width: 320, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let host = UIHostingController(rootView: table(short, live: true))
            host.safeAreaRegions = []
            @MainActor func height(_ lines: String, live: Bool = true) -> CGFloat {
                host.rootView = table(lines, live: live)
                return host.sizeThatFits(in: CGSize(width: 320, height: 8000)).height
            }
            let compact = height(short)
            let first = height(short.replacingOccurrences(of: "语文 | 90 分钟 | 略", with: "语文 | 90 分钟 | " + details))
            let all = height(long)
            XCTAssertGreaterThan(first, compact + 30)
            XCTAssertGreaterThanOrEqual(all, first + 2 * (first - compact) - 3)
            XCTAssertEqual(height(long, live: false), all, accuracy: 1)
            XCTAssertEqual(height(short, live: false), compact, accuracy: 1)

            let prefix = "| 语文 | 90 分钟 | "
            let one = height(prefix + "阅读")
            let expanded = height(prefix + details)
            let closed = height(prefix + details + " |")
            XCTAssertGreaterThan(expanded, one + 30)
            XCTAssertEqual(closed, expanded, accuracy: 1)
            let appended = height(prefix + details + " |\n| 数学 | 90 分钟 | " + details + " |")
            XCTAssertGreaterThan(appended, closed + 30)
        }
    }

    @MainActor
    func testWrappedTableDrawsAllRowsInChat() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.rootViewController = container
        window.overrideUserInterfaceStyle = .light
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        let table = """
        | 类别 | 用时 | 练习要点 |
        | --- | --- | --- |
        | 阅读 | 30 分 | 分清事实和观点，对照原文验证，标出关键句。[练习材料](https://example.org) |
        | 写作 | 45 分 | 论点、举例、分析、回应问题 |
        | 复查 | 10 分 | 检查遗漏、标点和段落之间的衔接。 |
        """
        let host = UIHostingController(rootView: MarkdownView(text: table).padding(12).background(Color.white))
        host.safeAreaRegions = []
        container.addChild(host)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        let size = host.sizeThatFits(in: CGSize(width: 390, height: 4000))
        XCTAssertGreaterThan(size.height, 180)
        guard size.height > 0, size.height < 4000 else { return XCTFail("Invalid table height") }
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "chat-wrapped-table"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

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
    func testLargeShowViewLoadsThroughTheBotRendererWithoutTruncation() async throws {
        // A durable tool receipt, synthetic HTML and a marker
        // after 64 KiB. No personal history, model, network or external URL.
        let html = "<!--" + String(repeating: "示意", count: 12_000) +
            "--><output id='end'>waiting</output><script>document.getElementById('end').textContent='complete'</script>"
        let args: JSON = ["view": ["type": "html", "html": .string(html), "summary": "demo"]]
        let encoded = try JSONEncoder().encode(args)
        XCTAssertGreaterThan(encoded.count, 64 * 1024)
        let call = ToolCall(id: "shown", name: "show_view", arguments: try JSON.parse(encoded),
                            rawArguments: String(decoding: encoded, as: UTF8.self), result: "The view is on screen.")
        let published = BotTurnEvents.publishedViews(in: [.tool(call)])
        guard case .tool(let ready)? = published.first else { return XCTFail("Card was dropped after the receipt") }
        let root = ready.arguments["view"]
        XCTAssertEqual(root["html"].string, html)

        @MainActor final class Probe {
            let start = ContinuousClock.now
            var mounted: Duration?
            var loaded: Duration?
            var loads = 0
        }
        let probe = Probe()
        let witness: FishCardWitness = { stage in
            if case .mounted = stage, probe.mounted == nil { probe.mounted = probe.start.duration(to: ContinuousClock.now) }
            if case .webLoaded = stage {
                probe.loads += 1
                if probe.loaded == nil { probe.loaded = probe.start.duration(to: ContinuousClock.now) }
            }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: BotShownView(title: "Demo", root: root).environment(\.fishCardWitness, witness))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let deadline = ContinuousClock.now + .seconds(20)
        // Force the initial SwiftUI layout now. Keep the same cold, 20-second
        // gate including layout. Don't preheat WebKit or run JS to wake it.
        host.view.layoutIfNeeded()
        var previousSample = ContinuousClock.now
        var longestGap = Duration.zero
        while (probe.mounted == nil || probe.loaded == nil) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            let sample = ContinuousClock.now
            longestGap = max(longestGap, previousSample.duration(to: sample))
            previousSample = sample
        }
        let mounted = probe.mounted
        let loaded = probe.loaded
        XCTAssertNotNil(mounted)
        var pending: [UIView] = [window]
        var web: WKWebView?
        while let item = pending.popLast() {
            if let found = item as? WKWebView { web = found; break }
            pending += item.subviews
        }
        let rendered = try XCTUnwrap(web)
        #if DEBUG && targetEnvironment(simulator)
        let stages = BotHTMLBlock.testNavigationStages(rendered)
        print("Fish HTML card: bytes=\(encoded.count) mount=\(String(describing: mounted)) finish=\(String(describing: loaded)) longestPoll=\(longestGap) \(stages) loading=\(rendered.isLoading) progress=\(rendered.estimatedProgress) visible=\(rendered.window === window)")
        #endif
        guard loaded != nil else { return XCTFail("Card navigation did not finish") }
        XCTAssertEqual(probe.loads, 1)
        XCTAssertTrue(rendered.window === window)
        XCTAssertFalse(rendered.configuration.websiteDataStore.isPersistent)
        let marker: String? = await withCheckedContinuation { continuation in
            rendered.evaluateJavaScript("document.getElementById('end')?.textContent") { value, _ in
                continuation.resume(returning: value as? String)
            }
        }
        XCTAssertEqual(marker, "complete")
    }

    @MainActor
    func testOversizeNoticeRequiresTheRealReceiptAndClearsOnSuccess() {
        let problem = "The view is 9300 bytes; the limit is 8192."
        let rejected = ToolCall(id: "big", name: "show_view", arguments: .null, rawArguments: "", result: problem)
        var next = ToolCall(id: "shown", name: "show_view", arguments: .null, rawArguments: "", result: "The view is on screen.")
        let first: [AssistantBlock] = [.tool(rejected), .text(id: "next", text: "explanation")]
        XCTAssertTrue(BotTurnEvents.shouldExplainLimit(in: first[...]))
        XCTAssertTrue(BotTurnEvents.publishedViews(in: first[...]).isEmpty)
        XCTAssertFalse(BotTurnEvents.shouldExplainLimit(in: (first + [.tool(next)])[...]))
        next.result = "The view is on screen; the user's answer arrives as their next message."
        XCTAssertFalse(BotTurnEvents.shouldExplainLimit(in: (first + [.tool(next)])[...]))
        for result in [nil, problem + " extra", "The view is 300 bytes; the limit is 8192.", ""] as [String?] {
            var unrelated = rejected
            unrelated.result = result
            XCTAssertFalse(BotTurnEvents.shouldExplainLimit(in: [.tool(unrelated)]))
            XCTAssertTrue(BotTurnEvents.shouldExplainLimit(in: (first + [.tool(unrelated)])[...]))
        }
        var other = rejected
        other.name = "mcp__server__show_view"
        XCTAssertFalse(BotTurnEvents.shouldExplainLimit(in: [.tool(other)]))
        other = rejected
        other.isError = true
        XCTAssertFalse(BotTurnEvents.shouldExplainLimit(in: [.tool(other)]))
    }

    @MainActor
    func testOnlyPublishedDisplayCardsCanAppearWhileBotKeepsWorking() {
        let view: JSON = ["type": "text", "text": "Preview"]
        let ready = ToolCall(id: "shown", name: "show_view", arguments: ["view": view],
                             rawArguments: "", result: "The view is on screen.")
        var pending = ready
        pending.result = nil
        var failed = ready
        failed.isError = true
        var form = ready
        form.result = "The view is on screen; the user's answer arrives as their next message."
        var other = ready
        other.name = "mcp__server__show_view"
        var missing = ready
        missing.arguments = .null
        let mixed: [AssistantBlock] = [.text(id: "draft", text: "not published"), .tool(pending),
            .tool(failed), .tool(form), .tool(other), .tool(missing), .tool(ready),
            .reasoning(id: "next", text: "private"), .tool(pending)]
        XCTAssertEqual(BotTurnEvents.publishedViews(in: mixed[...]), [.tool(ready)])
        XCTAssertTrue(BotTurnEvents.publishedViews(in: mixed.prefix(6)).isEmpty)
        XCTAssertEqual(BotTurnEvents.publishedViews(in: mixed[6...6]), [.tool(ready)])
    }

    @MainActor
    func testCompactBotCopyDefersCleanupAndKeepsANewerSelection() async throws {
        let text = "坐标图📈，代码量和总结。"
        let range = (text as NSString).range(of: "代码")
        let next = (text as NSString).range(of: "总结")
        let context = MessageMenuContext(fullText: text, allowSelectAll: false, quote: { _ in },
                                         shareText: text, saveMarkdown: .init(name: "text", text: text))
        let message = InlineSelectableTextView(attributedText: NSAttributedString(string: text),
                                               signature: "compact", menuContext: context)
        let coordinator = message.makeCoordinator()
        let view = message.makeTextView(coordinator: coordinator)
        let selection = ActiveTextSelectionCoordinator.shared
        var copies: [String] = []
        view.writeSelection = { copies.append($0) }
        defer { selection.clearSelection(in: view) }
        view.selectedRange = range
        selection.didSelect(in: view)
        let menu = try XCTUnwrap(coordinator.textView(view, editMenuForTextIn: range, suggestedActions: []))
        let actions = menu.children.compactMap { $0 as? UIMenu }.flatMap { $0.children }.compactMap { $0 as? UIAction }
        XCTAssertEqual(actions.count, 4)
        let copy = try XCTUnwrap(actions.first { $0.title == String(localized: "复制") })
        UIControl().sendAction(copy)
        XCTAssertEqual(view.selectedRange, range, "Do not tear down UIKit selection inside the action")
        view.selectedRange = next
        coordinator.textViewDidChangeSelection(view)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(view.selectedRange, next)
        XCTAssertEqual(copies, ["代码"])

        // A stale action can arrive even after the same characters are reselected.
        view.selectedRange = range
        selection.didSelect(in: view)
        UIControl().sendAction(copy)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(view.selectedRange, range)
        XCTAssertEqual(copies, ["代码", "代码"])
        XCTAssertNil(coordinator.textView(view, editMenuForTextIn: NSRange(location: NSNotFound, length: 1), suggestedActions: []))
        XCTAssertNil(coordinator.textView(view, editMenuForTextIn: NSRange(location: 1, length: Int.max), suggestedActions: []))

        #if targetEnvironment(simulator)
        // Exercise the real clipboard writer too. Read only after our own write.
        view.writeSelection = copyToPasteboard
        let fresh = try XCTUnwrap(coordinator.textView(view, editMenuForTextIn: range, suggestedActions: []))
        let edit = try XCTUnwrap(fresh.children.first as? UIMenu)
        let direct = try XCTUnwrap(edit.children.first as? UIAction)
        let before = UIPasteboard.general.changeCount
        UIControl().sendAction(direct)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        guard UIPasteboard.general.changeCount != before else { return XCTFail("Copy did not write") }
        XCTAssertTrue(UIPasteboard.general.string == "代码")
        XCTAssertEqual(view.selectedRange.length, 0)
        #endif
    }

    @MainActor
    func testExpandedBotMenuDeliversEachActionOnce() async throws {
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
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { done.resume() }
            }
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
