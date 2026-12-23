import SwiftUI
import UIKit

/// Context actions shown inside the native iOS 26 Liquid Glass `UIEditMenuInteraction`
/// when the reader long-presses text in a chat message.
struct MessageMenuContext {
    struct MarkdownExport {
        let name: String
        let text: String
    }

    struct UsageItem {
        let timeLabel: String
        let label: String
        let open: () -> Void
    }

    struct BotDMItem {
        let title: String
        let action: () -> Void
    }

    var fullText: String = ""
    var allowSelectAll: Bool = true
    var quote: ((String) -> Void)?
    var regenerate: (() -> Void)?
    var shareText: String?
    var saveMarkdown: MarkdownExport?
    var shareImage: (() -> Void)?
    var fork: (() -> Void)?
    var openBotDM: BotDMItem?
    var usage: UsageItem?
}

extension EnvironmentValues {
    @Entry var messageMenuContext = MessageMenuContext()
}

private extension UITextView {
    // Size/touch delivery belongs to the nearest scroller. Dismissal also needs
    // taps on neighbouring rows outside a nested horizontal scroller.
    func chatScrollAncestor(outermost: Bool) -> UIScrollView? {
        var result: UIScrollView?
        var parent = superview
        while let current = parent {
            if let scroll = current as? UIScrollView, scroll.isScrollEnabled {
                if !outermost { return scroll }
                result = scroll
            }
            parent = current.superview
        }
        return result
    }
}

/// Tracks selection across the separate text views in the chat timeline.
@MainActor
final class ActiveTextSelectionCoordinator: NSObject, UIGestureRecognizerDelegate {
    static let shared = ActiveTextSelectionCoordinator()
    private weak var activeView: UITextView?
    private var outsideTap: UITapGestureRecognizer?
    private(set) var revision: UInt64 = 0

    func didSelect(in view: UITextView) {
        revision &+= 1
        guard activeView !== view else { return }
        let previous = activeView
        activeView = view
        if let previous { reset(previous) }
        detachOutsideTap()
        guard view.window != nil else { return }
        // UIKit can put the expanded edit menu in the same window as the reply.
        // A window tap would dismiss it before its UIAction is delivered. Listen
        // only within the timeline (or the text itself for standalone views).
        let host = view.chatScrollAncestor(outermost: true) ?? view
        let tap = UITapGestureRecognizer(target: self, action: #selector(didTapToDismiss(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        host.addGestureRecognizer(tap)
        outsideTap = tap
    }

    func didClear(in view: UITextView) {
        if activeView === view {
            activeView = nil
            detachOutsideTap()
        }
    }

    func clearSelection(in expected: UITextView? = nil) {
        guard let view = activeView, expected == nil || view === expected else { return }
        activeView = nil
        detachOutsideTap()
        reset(view)
    }

    private func detachOutsideTap() {
        if let outsideTap { outsideTap.view?.removeGestureRecognizer(outsideTap) }
        outsideTap = nil
    }

    @objc private func didTapToDismiss(_ tap: UITapGestureRecognizer) {
        if tap === outsideTap { clearSelection() }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let activeView else { return false }
        let point = touch.location(in: activeView)
        // Most taps are far from either handle. Measuring carets can trigger text layout.
        guard activeView.bounds.insetBy(dx: -16, dy: -16).contains(point) else { return true }
        let handles = activeView.selectedTextRange.map {
            [activeView.caretRect(for: $0.start), activeView.caretRect(for: $0.end)]
        } ?? []
        return Self.shouldDismiss(at: point, handles: handles)
    }

    static func shouldDismiss(at point: CGPoint, handles: [CGRect]) -> Bool {
        // Handles can extend beyond the text view. Only reserve space at the actual endpoints.
        !handles.contains { !$0.isNull && !$0.isInfinite && $0.insetBy(dx: -16, dy: -16).contains(point) }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    private func reset(_ view: UITextView) {
        // UIKit owns edit-menu dismissal. Do not dismiss the same interaction
        // a second time or invalidate its selection while it dispatches a command.
        if view.isFirstResponder { view.resignFirstResponder() }
        collapse(view)
    }

    func collapse(_ view: UITextView) {
        let range = view.selectedRange
        guard range.length > 0, range.location != NSNotFound else { return }
        view.selectedRange = NSRange(location: min(max(range.location, 0), view.textStorage.length), length: 0)
    }
}

/// Non-scrolling, auto-sizing read-only `UITextView` (TextKit 2) that provides Claude-style
/// inline drag-handle text selection directly inside chat messages and a clean, filtered native
/// iOS 26 Liquid Glass `UIEditMenuInteraction` (`复制 | 全选 | 引用 | ... >`).
struct InlineSelectableTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    let signature: String
    let menuContext: MessageMenuContext
    var renderInputs: SelectableMarkdownBuilder.RenderInputs? = nil
    var streamingPrefix: SelectableMarkdownBuilder.PrefixUpdate? = nil
    var expandToProposedWidth: Bool = true
    var lineLimit: Int? = nil
    var selectionTint: UIColor? = nil
    var allowsSelection = true
    var quoteRanges: [NSRange] = []
    var onOpenURL: ((URL) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(menuContext: menuContext, onOpenURL: onOpenURL)
    }

    func makeUIView(context: Context) -> SizingTextView {
        makeTextView(coordinator: context.coordinator)
    }

    func makeTextView(coordinator: Coordinator) -> SizingTextView {
        // Let UIKit create the TextKit 2 container and leave room for glyphs from fallback fonts.
        let view = SizingTextView(usingTextLayoutManager: true)
        view.delegate = coordinator
        view.isEditable = false
        view.isSelectable = allowsSelection
        view.isScrollEnabled = false
        // This text is a self-sizing row. Only the conversation's outer scroll
        // view owns bar effects; a second edge fade can obscure the first line.
        if #available(iOS 26.0, *) {
            view.topEdgeEffect.isHidden = true
            view.bottomEdgeEffect.isHidden = true
        }
        view.clipsToBounds = false
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 3, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.maximumNumberOfLines = lineLimit ?? 0
        view.textContainer.lineBreakMode = lineLimit != nil ? .byTruncatingTail : .byWordWrapping
        view.dataDetectorTypes = []
        view.isFindInteractionEnabled = false
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.adjustsFontForContentSizeCategory = true
        view.linkTextAttributes = [
            .foregroundColor: UIColor.link,
        ]
        view.tintColor = selectionTint ?? (UIColor(named: "Ink") ?? .label)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        view.attributedText = attributedText
        view.setQuoteRanges(quoteRanges)
        #if DEBUG && targetEnvironment(simulator)
        view.witnessStudyFraction()
        #endif
        coordinator.lastSignature = signature
        coordinator.lastRenderInputs = renderInputs
        coordinator.writtenPrefix = allowsSelection ? nil : streamingPrefix?.next
        return view
    }

    func updateUIView(_ view: SizingTextView, context: Context) {
        updateTextView(view, coordinator: context.coordinator)
    }

    func updateTextView(_ view: SizingTextView, coordinator: Coordinator) {
        coordinator.menuContext = menuContext
        coordinator.onOpenURL = onOpenURL
        // Streaming and completed prose share one TextKit container. Finalization can
        // enable the standard interaction without replacing the view or its text.
        if view.isSelectable != allowsSelection {
            coordinator.writtenPrefix = nil
            if !allowsSelection { ActiveTextSelectionCoordinator.shared.clearSelection(in: view) }
            view.isSelectable = allowsSelection
            coordinator.sizes.removeAll(keepingCapacity: true)
        }
        let desiredTint = selectionTint ?? (UIColor(named: "Ink") ?? .label)
        if view.tintColor != desiredTint {
            view.tintColor = desiredTint
        }
        let targetLines = lineLimit ?? 0
        if view.textContainer.maximumNumberOfLines != targetLines {
            view.textContainer.maximumNumberOfLines = targetLines
            view.setQuoteRanges(quoteRanges)
            view.textContainer.lineBreakMode = lineLimit != nil ? .byTruncatingTail : .byWordWrapping
            coordinator.sizes.removeAll(keepingCapacity: true)
            view.invalidateIntrinsicContentSize()
        }
        // Only rewrite `attributedText` when the rendered content or appearance actually changed,
        // so active selection handles and the Liquid Glass edit menu never reset or stutter mid-drag.
        if coordinator.lastSignature != signature || coordinator.lastRenderInputs != renderInputs {
            ActiveTextSelectionCoordinator.shared.clearSelection(in: view)
            coordinator.lastSignature = signature
            coordinator.lastRenderInputs = renderInputs
            coordinator.sizes.removeAll(keepingCapacity: true)
            // Only the builder can certify that the exact attributed prefix was reused.
            // Coalesced updates, new styles, a different row or a selection transition
            // must not inherit a previous view's text just because the lengths match.
            var preserved = 0
            if !allowsSelection, let reused = streamingPrefix?.reused,
               coordinator.writtenPrefix === reused, reused.length > 0,
               reused.length <= view.textStorage.length, reused.length <= attributedText.length {
                let end = reused.length
                preserved = end
                let tail = attributedText.attributedSubstring(from: NSRange(location: end, length: attributedText.length - end))
                view.textStorage.replaceCharacters(in: NSRange(location: end, length: view.textStorage.length - end), with: tail)
                #if DEBUG && targetEnvironment(simulator)
                coordinator.tailWrites += 1
                #endif
            } else {
                view.attributedText = attributedText
            }
            coordinator.writtenPrefix = allowsSelection ? nil : streamingPrefix?.next
            view.setQuoteRanges(quoteRanges, preserved: preserved)
            #if DEBUG && targetEnvironment(simulator)
            view.witnessStudyFraction()
            #endif
            view.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SizingTextView, context: Context) -> CGSize? {
        fittedSize(width: proposal.width, view: uiView, coordinator: context.coordinator)
    }

    func fittedSize(width: CGFloat?, view: SizingTextView, coordinator: Coordinator) -> CGSize? {
        guard let width, width.isFinite, width > 0 else { return nil }
        // SwiftUI can alternate proposed widths during one layout. Neither
        // measurement is valid until UIKit has received this exact content.
        let installed = coordinator.lastSignature == signature && coordinator.lastRenderInputs == renderInputs
        if installed, let hit = coordinator.sizes.first(where: {
            $0.width == width && $0.expand == expandToProposedWidth
        }) { return hit.size }
        let fitted = view.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        let size = CGSize(
            width: expandToProposedWidth ? width : min(ceil(fitted.width), width),
            height: ceil(fitted.height)
        )
        if installed {
            if coordinator.sizes.count == 2 { coordinator.sizes.removeFirst() }
            coordinator.sizes.append((width, expandToProposedWidth, size))
        }
        return size
    }

    final class SizingTextView: UITextView {
        // Paint the rule outside the glyphs. It spans wrapped lines, doesn't become
        // part of a copied quote, and doesn't split the continuous selection range.
        private var quoteRanges: [NSRange] = []
        private var quoteWidth: CGFloat?
        private var quoteLayer: CAShapeLayer?

        func setQuoteRanges(_ ranges: [NSRange], preserved: Int = 0) {
            // A sealed paragraph includes its newline. Appending below it
            // cannot move the rule in this top-aligned, non-scrolling view.
            if preserved > 0, quoteWidth != nil, ranges == quoteRanges,
               ranges.allSatisfy({ NSMaxRange($0) < preserved }) { return }
            quoteRanges = ranges
            quoteWidth = nil
            if ranges.isEmpty {
                quoteLayer?.removeFromSuperlayer()
                quoteLayer = nil
            } else {
                setNeedsLayout()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !quoteRanges.isEmpty, bounds.width > 0, bounds.height > 0, quoteWidth != bounds.width else { return }
            var resolved = 0
            let path = UIBezierPath()
            for range in quoteRanges where range.length > 0 && NSMaxRange(range) <= textStorage.length {
                guard let start = position(from: beginningOfDocument, offset: range.location),
                      let end = position(from: beginningOfDocument, offset: NSMaxRange(range)) else { continue }
                let top = caretRect(for: start).minY
                let bottom = caretRect(for: end).maxY
                guard top.isFinite, bottom.isFinite, bottom > top else { continue }
                let left = baseWritingDirection(for: start, in: .forward) == .rightToLeft ? bounds.width - 3 : 0
                resolved += 1
                path.append(UIBezierPath(roundedRect: CGRect(x: left, y: top, width: 3, height: bottom - top), cornerRadius: 1.5))
            }
            // TextKit may still be resolving positions during the first layout.
            quoteWidth = resolved == quoteRanges.count ? bounds.width : nil
            let rule = quoteLayer ?? CAShapeLayer()
            if rule.superlayer == nil { layer.addSublayer(rule) }
            quoteLayer = rule
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rule.path = path.cgPath
            rule.fillColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection).withAlphaComponent(0.42).cgColor
            CATransaction.commit()
        }

        #if DEBUG && targetEnvironment(simulator)
        // Observe the assigned UIKit content, never ask the renderer to redraw or
        // populate the cache. In particular a pending/raw fraction must not pass.
        func witnessStudyFraction() {
            guard TimelineFixture.studyLayoutRequested, let nonce = TimelineFixture.visualRun else { return }
            let id = "Firefly.Fraction." + nonce
            let text = textStorage
            let anchor = (text.string as NSString).range(of: "中文分式：")
            if anchor.location != NSNotFound, NSMaxRange(anchor) < text.length,
               let fraction = text.attribute(.attachment, at: NSMaxRange(anchor), effectiveRange: nil) as? NSTextAttachment,
               let image = fraction.image, image.size.width > 0, image.size.height > 0,
               fraction.bounds.width > 0, fraction.bounds.height > 0 {
                accessibilityIdentifier = id
            } else if accessibilityIdentifier == id {
                accessibilityIdentifier = nil
            }
        }
        #endif

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                ActiveTextSelectionCoordinator.shared.clearSelection(in: self)
                return
            }
            // Deliver touches to the text immediately. UIKit owns the selection recognizers.
            if let scroll = chatScrollAncestor(outermost: false), scroll.delaysContentTouches {
                scroll.delaysContentTouches = false
            }
        }

        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            if result {
                ActiveTextSelectionCoordinator.shared.didClear(in: self)
                ActiveTextSelectionCoordinator.shared.collapse(self)
            }
            return result
        }

        var writeSelection: @MainActor (String) -> Void = copyToPasteboard

        override func copy(_ sender: Any?) {
            // Hardware shortcuts bypass the edit-menu delegate. Keep UIKit's
            // rich copy for ordinary selections and decode formula runs only.
            let range = selectedRange
            guard isSelectable, range.length > 0, range.location >= 0,
                  range.location <= textStorage.length, range.length <= textStorage.length - range.location else { return }
            var hasFormula = false
            textStorage.enumerateAttribute(SelectableMarkdownBuilder.formulaAttribute, in: range) { value, _, stop in
                if value is String { hasFormula = true; stop.pointee = true }
            }
            guard hasFormula else { return super.copy(sender) }
            writeSelection(SelectableMarkdownBuilder.readableSelection(in: textStorage, range: range))
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            // Keep copy/select/selectAll enabled so UIKit surfaces native selection & selectAll,
            // while disallowing editing/lookup/translate/speak selectors even from shortcuts.
            if action == #selector(UIResponderStandardEditActions.copy(_:))
                || action == #selector(UIResponderStandardEditActions.select(_:))
                || action == #selector(UIResponderStandardEditActions.selectAll(_:)) {
                return super.canPerformAction(action, withSender: sender)
            }
            return false
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var menuContext: MessageMenuContext
        var onOpenURL: ((URL) -> Void)?
        var shareItems: @MainActor ([Any], UIView?) -> Void = presentShareSheet
        var lastSignature: String = ""
        var lastRenderInputs: SelectableMarkdownBuilder.RenderInputs?
        var writtenPrefix: NSAttributedString?
        #if DEBUG && targetEnvironment(simulator)
        var tailWrites = 0
        #endif
        var sizes: [(width: CGFloat, expand: Bool, size: CGSize)] = []

        init(menuContext: MessageMenuContext, onOpenURL: ((URL) -> Void)?) {
            self.menuContext = menuContext
            self.onOpenURL = onOpenURL
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            if textView.selectedRange.length > 0 {
                ActiveTextSelectionCoordinator.shared.didSelect(in: textView)
            } else if !textView.isFirstResponder {
                ActiveTextSelectionCoordinator.shared.didClear(in: textView)
            }
        }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content, let onOpenURL {
                return UIAction { [weak textView] _ in
                    if let textView { ActiveTextSelectionCoordinator.shared.clearSelection(in: textView) }
                    onOpenURL(url)
                }
            }
            return defaultAction
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            let nsText = (textView.attributedText?.string ?? textView.text ?? "") as NSString
            guard range.location != NSNotFound, range.location >= 0, range.location <= nsText.length,
                  range.length >= 0, range.length <= nsText.length - range.location else { return nil }
            let safeRange = range
            let selected = safeRange.length > 0
                ? SelectableMarkdownBuilder.readableSelection(in: textView.attributedText, range: safeRange)
                : ""
            let trimmedSelected = selected.trimmingCharacters(in: .whitespacesAndNewlines)

            // Freeze the payload in the menu, then let UIKit return from UIAction before
            // changing focus, writing the pasteboard or presenting another controller.
            // A new selection on the very same view must survive the queued cleanup.
            let selection = ActiveTextSelectionCoordinator.shared
            let revision = selection.revision
            func messageAction(_ title: String, _ icon: String,
                               perform: @escaping @MainActor (UITextView?) -> Void) -> UIAction {
                UIAction(title: title, image: UIImage(systemName: icon)) { [weak textView] _ in
                    DispatchQueue.main.async { [weak textView] in
                        if let textView, selection.revision == revision, textView.selectedRange == safeRange {
                            selection.clearSelection(in: textView)
                        }
                        perform(textView)
                    }
                }
            }

            // 1. 「复制」 (replaces system 「拷贝」) + 「全选」
            let copyPayload = trimmedSelected.isEmpty
                ? (menuContext.fullText.isEmpty ? (nsText as String) : menuContext.fullText)
                : selected
            let writeSelection = (textView as? SizingTextView)?.writeSelection ?? copyToPasteboard
            let copyAction = messageAction(String(localized: "复制"), "doc.on.doc") { _ in
                writeSelection(copyPayload)
            }
            var editItems: [UIMenuElement] = [copyAction]
            if menuContext.allowSelectAll {
                if let nativeSelectAll = Self.findSelectAll(in: suggestedActions) {
                    editItems.append(nativeSelectAll)
                } else if safeRange.length < nsText.length {
                    editItems.append(UIAction(title: String(localized: "全选"), image: UIImage(systemName: "selection.pin.in.out")) { [weak textView] _ in
                        textView?.selectAll(nil)
                    })
                }
            }
            let standardGroup = UIMenu(title: "", image: nil, identifier: .standardEdit, options: .displayInline, children: editItems)

            // 2. Existing Firefly message actions (no 查询/翻译/搜索网页/学习/朗读/表情回应)
            var messageItems: [UIMenuElement] = []
            if let quote = menuContext.quote {
                let quotePayload = trimmedSelected.isEmpty ? menuContext.fullText : selected
                if !quotePayload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    messageItems.append(messageAction(String(localized: "引用"), "quote.opening") { _ in
                        quote(quotePayload)
                    })
                }
            }
            if let regenerate = menuContext.regenerate {
                messageItems.append(messageAction(String(localized: "重新生成"), "arrow.clockwise") { _ in
                    regenerate()
                })
            }
            if let shareText = menuContext.shareText {
                messageItems.append(messageAction(String(localized: "分享"), "square.and.arrow.up") { [shareItems] anchor in
                    shareItems([shareText], anchor)
                })
            }
            if let md = menuContext.saveMarkdown {
                messageItems.append(messageAction(String(localized: "存为 Markdown 文件"), "arrow.down.doc") { [shareItems] anchor in
                    let safe = md.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent(safe.isEmpty ? "reply" : safe)
                        .appendingPathExtension("md")
                    if (try? md.text.write(to: url, atomically: true, encoding: .utf8)) != nil {
                        shareItems([url], anchor)
                    }
                })
            }
            if let shareImage = menuContext.shareImage {
                messageItems.append(messageAction(String(localized: "分享为图片"), "photo.on.rectangle") { _ in
                    shareImage()
                })
            }
            if let fork = menuContext.fork {
                messageItems.append(messageAction(String(localized: "从这里分叉"), "arrow.triangle.branch") { _ in
                    fork()
                })
            }
            if let openBot = menuContext.openBotDM {
                messageItems.append(messageAction(openBot.title, "bubble.left") { _ in
                    openBot.action()
                })
            }

            var sections: [UIMenuElement] = [standardGroup]
            if !messageItems.isEmpty {
                sections.append(UIMenu(title: "", options: .displayInline, children: messageItems))
            }
            if let usage = menuContext.usage {
                let usageAction = messageAction(usage.label, "chart.bar") { _ in
                    usage.open()
                }
                sections.append(UIMenu(title: usage.timeLabel, options: .displayInline, children: [usageAction]))
            }
            return UIMenu(children: sections)
        }

        private static func findSelectAll(in elements: [UIMenuElement]) -> UIMenuElement? {
            for el in elements {
                if let cmd = el as? UICommand, cmd.action == #selector(UIResponderStandardEditActions.selectAll(_:)) {
                    return cmd
                }
                if let menu = el as? UIMenu, let hit = findSelectAll(in: menu.children) {
                    return hit
                }
            }
            return nil
        }
    }
}

/// Builds a rich `NSAttributedString` from consecutive text-based `MarkdownBlock` items
/// (headings, paragraphs, lists, blockquotes) so the reader can drag selection handles
/// seamlessly across multiple paragraphs of a reply, just like Claude iOS.
@MainActor
enum SelectableMarkdownBuilder {
    /// A paragraph decoration kept out of the copied string and painted by TextKit's
    /// enclosing view. Keeping it as an attribute preserves a single selection range.
    private static let quoteAttribute = NSAttributedString.Key("dsh.markdown.quote")
    static let formulaAttribute = NSAttributedString.Key("firefly.markdown.formula")
    private static let formulaOccurrence = NSAttributedString.Key("firefly.markdown.formulaOccurrence")

    static func readableSelection(in text: NSAttributedString?, range: NSRange) -> String {
        guard let text else { return "" }
        let safe = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        guard safe.length > 0 else { return "" }
        var result = ""
        text.enumerateAttribute(formulaAttribute, in: safe) { value, span, _ in
            if let source = value as? String {
                // Equal neighbours may share a source run. Each occurrence can
                // itself span several attachments separated by wrap points.
                text.enumerateAttribute(formulaOccurrence, in: span) { _, _, _ in result += source }
            } else {
                result += (text.string as NSString).substring(with: span)
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                    .replacingOccurrences(of: "\t", with: " ")
            }
        }
        return result
    }

    // The sealed paragraphs already know where their quote rules and
    // widest attachments are. Never rescan the whole string on each token.
    fileprivate struct Geometry {
        var quotes: [NSRange] = []
        var minimumWidth: CGFloat = 0

        mutating func includeAttachments(in text: NSAttributedString, from start: Int) {
            let tail = NSRange(location: start, length: text.length - start)
            var width = minimumWidth
            text.enumerateAttribute(.attachment, in: tail) { value, range, _ in
                guard let attachment = value as? NSTextAttachment else { return }
                let paragraph = text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
                width = max(width, ceil(attachment.bounds.width + (paragraph?.headIndent ?? 0)))
            }
            minimumWidth = width
        }
    }

    /// The lookup bucket may collide. Equality must still verify the text, the effective
    /// file mapping and its owner before reusing attributed links or UIKit state.
    struct RenderInputs: Equatable {
        let source: String
        let blocks: [MarkdownBlock]
        let linksFiles: Bool
        let fileMentions: [String: String]
        let scope: FileLinkScope?
        let dark: Bool
        let style: MarkdownReadingStyle
    }

    struct PrefixUpdate {
        let reused: NSAttributedString?
        let next: NSAttributedString?
    }

    struct BuiltResult {
        let streamingPrefix: PrefixUpdate?
        let attributed: NSAttributedString
        let signature: String
        let inputs: RenderInputs
        let quoteRanges: [NSRange]
        let minimumWidth: CGFloat
    }

    private final class CacheBox: NSObject {
        let result: BuiltResult
        init(_ result: BuiltResult) { self.result = result }
    }

    private static let cache: NSCache<NSString, CacheBox> = {
        let c = NSCache<NSString, CacheBox>()
        c.countLimit = 256
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()

    /// Owned by the live row. At most one sealed prefix survives an update. The
    /// changing tail never enters the finished-message cache. An unresolved image
    /// cannot be frozen, otherwise the eventual KaTeX result would never appear.
    final class LivePrefix {
        fileprivate var inputs: RenderInputs?
        fileprivate var body: NSAttributedString?
        fileprivate weak var reused: NSAttributedString?
        fileprivate var attachments = 0
        fileprivate var geometry = Geometry()
        fileprivate var endGap: CGFloat = 0

        func reset() {
            inputs = nil
            body = nil
            attachments = 0
            geometry = Geometry()
            endGap = 0
        }
    }

    static func buildCached(
        cacheKey: String,
        source: String,
        blocks: [MarkdownBlock],
        dark: Bool,
        linksFiles: Bool,
        fileMentions: [String: String],
        scope: FileLinkScope?,
        style: MarkdownReadingStyle = .init(),
        livePrefix: LivePrefix? = nil
    ) -> BuiltResult {
        let isRemote = scope?.isRemote == true
        let inputs = RenderInputs(
            source: source, blocks: blocks, linksFiles: linksFiles,
            fileMentions: linksFiles ? fileMentions : [:],
            scope: (linksFiles || isRemote) ? scope : nil, dark: dark, style: style
        )
        let key = cacheKey as NSString
        if livePrefix == nil, let hit = cache.object(forKey: key), hit.result.inputs == inputs {
            return hit.result
        }
        var geometry = Geometry()
        var attachments = 0
        var pendingAttachments = false
        let attributed = build(
            blocks: blocks,
            dark: dark,
            linksFiles: linksFiles,
            fileMentions: fileMentions,
            isRemote: isRemote,
            geometry: &geometry,
            attachmentCount: &attachments,
            pendingAttachments: &pendingAttachments,
            style: style, livePrefix: livePrefix, liveInputs: livePrefix == nil ? nil : inputs
        )
        let signature = "\(cacheKey)|\(attributed.length)|\(attachments)"
        let built = BuiltResult(
            streamingPrefix: livePrefix.map { PrefixUpdate(reused: $0.reused, next: $0.body) },
            attributed: attributed, signature: signature, inputs: inputs,
            quoteRanges: geometry.quotes,
            minimumWidth: geometry.minimumWidth
        )
        let cost = source.utf8.count + attributed.length * 4 + attachments * 4096
        if livePrefix == nil, !pendingAttachments, cost <= 512 * 1024 {
            cache.setObject(CacheBox(built), forKey: key, cost: max(1, cost))
        }
        return built
    }

    static func build(
        blocks: [MarkdownBlock],
        dark: Bool,
        linksFiles: Bool,
        fileMentions: [String: String],
        isRemote: Bool,
        style: MarkdownReadingStyle = .init()
    ) -> NSAttributedString {
        var geometry = Geometry()
        var attachments = 0
        var pendingAttachments = false
        return build(
            blocks: blocks,
            dark: dark,
            linksFiles: linksFiles,
            fileMentions: fileMentions,
            isRemote: isRemote,
            geometry: &geometry,
            attachmentCount: &attachments,
            pendingAttachments: &pendingAttachments,
            style: style
        )
    }

    private static func build(
        blocks: [MarkdownBlock],
        dark: Bool,
        linksFiles: Bool,
        fileMentions: [String: String],
        isRemote: Bool,
        geometry: inout Geometry,
        attachmentCount: inout Int,
        pendingAttachments: inout Bool,
        style: MarkdownReadingStyle,
        livePrefix: LivePrefix? = nil,
        liveInputs: RenderInputs? = nil
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let ink = UIColor(named: "Ink") ?? .label
        let secondary = UIColor(named: "TextSecondary") ?? .secondaryLabel
        let bubble = UIColor(named: "Bubble") ?? .secondarySystemFill

        var start = 0
        livePrefix?.reused = nil
        if let livePrefix, let previous = livePrefix.inputs, let prefix = livePrefix.body,
           let current = liveInputs, previous.dark == current.dark, previous.style == current.style,
           previous.linksFiles == current.linksFiles, previous.fileMentions == current.fileMentions,
           previous.scope == current.scope, previous.blocks.count < blocks.count,
           blocks.starts(with: previous.blocks),
           style.gap(from: previous.blocks.last, to: blocks[previous.blocks.count]) == livePrefix.endGap {
            start = previous.blocks.count
            livePrefix.reused = prefix
            out.append(prefix)
            attachmentCount = livePrefix.attachments
            geometry = livePrefix.geometry
        } else { livePrefix?.reset() }

        for blockIndex in start..<blocks.count {
            let block = blocks[blockIndex]
            let isLastBlock = blockIndex == blocks.count - 1
            let gap = isLastBlock ? 0 : style.gap(from: block, to: blocks[blockIndex + 1])
            if isLastBlock, start != blockIndex, let livePrefix, let current = liveInputs {
                if !pendingAttachments, out.length <= 128 * 1024 {
                    livePrefix.inputs = RenderInputs(source: "", blocks: Array(blocks.dropLast()),
                        linksFiles: current.linksFiles, fileMentions: current.fileMentions, scope: current.scope,
                        dark: current.dark, style: current.style)
                    livePrefix.body = NSAttributedString(attributedString: out)
                    livePrefix.attachments = attachmentCount
                    livePrefix.geometry = geometry
                    livePrefix.endGap = style.gap(from: blocks[blockIndex - 1], to: block)
                } else { livePrefix.reset() }
            }
            let blockStart = out.length
            let previousAttachments = attachmentCount
            switch block {
            case .heading(let level, let text):
                let baseFont = style.heading(level)
                let para = NSMutableParagraphStyle()
                para.lineSpacing = style.headingLineSpacing
                para.paragraphSpacing = gap
                let headingStart = out.length
                out.append(renderInline(
                    text,
                    baseFont: baseFont,
                    textColor: ink,
                    codeBg: bubble,
                    paragraph: para,
                    dark: dark,
                    linksFiles: linksFiles,
                    fileMentions: fileMentions,
                    isRemote: isRemote,
                    style: style, cacheInline: livePrefix == nil || !isLastBlock,
                    attachmentCount: &attachmentCount,
                    pendingAttachments: &pendingAttachments
                ))
                if out.length > headingStart {
                    out.addAttribute(.accessibilityTextHeadingLevel, value: NSNumber(value: level),
                                     range: NSRange(location: headingStart, length: out.length - headingStart))
                }
                if !isLastBlock {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
                }

            case .paragraph(let text):
                let baseFont = style.body
                let para = NSMutableParagraphStyle()
                para.lineSpacing = style.lineSpacing
                para.paragraphSpacing = gap
                out.append(renderInline(
                    text,
                    baseFont: baseFont,
                    textColor: ink,
                    codeBg: bubble,
                    paragraph: para,
                    dark: dark,
                    linksFiles: linksFiles,
                    fileMentions: fileMentions,
                    isRemote: isRemote,
                    style: style, cacheInline: livePrefix == nil || !isLastBlock,
                    attachmentCount: &attachmentCount,
                    pendingAttachments: &pendingAttachments
                ))
                if !isLastBlock {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
                }

            case .list(let items, _):
                let baseFont = style.body
                let markerFont = style.markerFont
                let markers = style.markers(for: items)
                for (itemIdx, item) in items.enumerated() {
                    let isLastItem = itemIdx == items.count - 1
                    let marker = markers[itemIdx]
                    let para = NSMutableParagraphStyle()
                    para.lineSpacing = style.lineSpacing
                    para.firstLineHeadIndent = marker.leading
                    para.headIndent = marker.content
                    para.tabStops = [NSTextTab(textAlignment: .natural, location: marker.content, options: [:])]
                    para.paragraphSpacing = isLastItem ? gap : markers[itemIdx + 1].gapBefore

                    out.append(NSAttributedString(string: marker.text + "\t", attributes: [
                        .font: markerFont,
                        .foregroundColor: secondary,
                        .paragraphStyle: para,
                    ]))
                    out.append(renderInline(
                        item.text,
                        baseFont: baseFont,
                        textColor: ink,
                        codeBg: bubble,
                        paragraph: para,
                        dark: dark,
                        linksFiles: linksFiles,
                        fileMentions: fileMentions,
                        isRemote: isRemote,
                        style: style, cacheInline: livePrefix == nil || !isLastBlock || !isLastItem,
                        attachmentCount: &attachmentCount,
                        pendingAttachments: &pendingAttachments
                    ))
                    if !(isLastItem && isLastBlock) {
                        out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
                    }
                }

            case .quote(let text):
                let baseFont = style.body
                let para = NSMutableParagraphStyle()
                para.lineSpacing = style.lineSpacing
                para.firstLineHeadIndent = style.quoteInset
                para.headIndent = style.quoteInset
                para.paragraphSpacing = gap
                let quoteStart = out.length
                out.append(renderInline(
                    text,
                    baseFont: baseFont,
                    textColor: secondary,
                    codeBg: bubble,
                    paragraph: para,
                    dark: dark,
                    linksFiles: linksFiles,
                    fileMentions: fileMentions,
                    isRemote: isRemote,
                    style: style, cacheInline: livePrefix == nil || !isLastBlock,
                    attachmentCount: &attachmentCount,
                    pendingAttachments: &pendingAttachments
                ))
                let range = NSRange(location: quoteStart, length: out.length - quoteStart)
                if range.length > 0 {
                    out.addAttribute(quoteAttribute, value: true, range: range)
                    geometry.quotes.append(range)
                }
                if !isLastBlock {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
                }

            default:
                break
            }
            if attachmentCount > previousAttachments {
                geometry.includeAttachments(in: out, from: blockStart)
            }
        }
        return out
    }

    static func plain(
        _ text: String,
        monospaced: Bool = false,
        lineSpacing: CGFloat = 3,
        color: UIColor? = nil
    ) -> NSAttributedString {
        let baseSize = UIFont.preferredFont(forTextStyle: .body).pointSize
        let font = monospaced
            ? UIFont.monospacedSystemFont(ofSize: baseSize, weight: .regular)
            : UIFont.preferredFont(forTextStyle: .body)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = lineSpacing
        return NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color ?? (UIColor(named: "Ink") ?? .label),
            .paragraphStyle: para,
        ])
    }

    private static func renderInline(
        _ text: String,
        baseFont: UIFont,
        textColor: UIColor,
        codeBg: UIColor,
        paragraph: NSParagraphStyle,
        dark: Bool,
        linksFiles: Bool,
        fileMentions: [String: String],
        isRemote: Bool,
        style: MarkdownReadingStyle,
        cacheInline: Bool,
        attachmentCount: inout Int,
        pendingAttachments: inout Bool
    ) -> NSAttributedString {
        var source = cacheInline ? MarkdownCache.inline(text) : MarkdownCache.render(text)
        if linksFiles && !fileMentions.isEmpty { source = MarkdownView.linkMentionsPublic(source, fileMentions) }
        if isRemote { source = MarkdownView.linkRemotePaths(source) }

        let result = NSMutableAttributedString()
        var previousLink: URL?
        let size = baseFont.pointSize

        for run in source.runs {
            let runText = String(source[run.range].characters)
            if let link = run.link, link != previousLink,
               (link.scheme == "http" || link.scheme == "https") {
                if let iconAttachment = linkIconAttachment(for: link, size: size, paragraph: paragraph) {
                    result.append(iconAttachment)
                    attachmentCount += 1
                } else {
                    pendingAttachments = true
                }
            }
            previousLink = run.link

            if let formula = run[MathFormulaKey.self] {
                for _ in runText {
                    let state = MathTypesetter.renderState(formula, size: size)
                    if case .ready(let math) = state {
                        let formulaStart = result.length
                        for (idx, piece) in math.picture(dark: dark).parts.enumerated() {
                            if idx > 0 {
                                result.append(NSAttributedString(string: "\u{200B}", attributes: [.font: baseFont, .paragraphStyle: paragraph]))
                            }
                            let rendered = math.tinted ? piece.withTintColor(textColor, renderingMode: .alwaysOriginal) : piece
                            let att = NSTextAttachment()
                            att.image = rendered
                            att.accessibilityLabel = idx == 0 ? formula.latex : ""
                            att.bounds = CGRect(x: 0, y: -math.descent, width: piece.size.width, height: piece.size.height)
                            let attStr = NSMutableAttributedString(attachment: att)
                            attStr.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: attStr.length))
                            result.append(attStr)
                            attachmentCount += 1
                        }
                        let range = NSRange(location: formulaStart, length: result.length - formulaStart)
                        if range.length > 0 {
                            result.addAttributes([formulaAttribute: formula.source, formulaOccurrence: NSNumber(value: formulaStart)], range: range)
                        }
                    } else {
                        // A cached fallback would skip the observable KaTeX slot on subsequent
                        // draws, so the text could never pick up its finished image.
                        if case .pending = state { pendingAttachments = true }
                        result.append(NSAttributedString(string: formula.source, attributes: [
                            .font: UIFont.monospacedSystemFont(ofSize: size * 0.9, weight: .regular),
                            .foregroundColor: textColor,
                            .paragraphStyle: paragraph,
                        ]))
                    }
                }
                continue
            }

            let intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code) && run.link == nil
            let isBold = intent.contains(.stronglyEmphasized)
            let isItalic = intent.contains(.emphasized)
            let isStrike = intent.contains(.strikethrough)

            var attrs: [NSAttributedString.Key: Any] = [
                .font: style.inlineFont(baseFont, bold: isBold, italic: isItalic, code: isCode),
                .foregroundColor: run.link != nil ? UIColor.link : textColor,
                .paragraphStyle: paragraph,
            ]
            if isCode {
                attrs[.backgroundColor] = codeBg
            }
            if isStrike {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link {
                attrs[.link] = link
            }
            result.append(NSAttributedString(string: runText, attributes: attrs))
        }
        return result
    }

    private static func linkIconAttachment(for url: URL, size: CGFloat, paragraph: NSParagraphStyle) -> NSAttributedString? {
        guard let tile = LinkIcons.shared.tile(for: url) else { return nil }
        let side = round(size * 0.95)
        let att = NSTextAttachment()
        att.image = tile
        att.bounds = CGRect(x: 0, y: -round(size * 0.14), width: side, height: side)
        let out = NSMutableAttributedString(attachment: att)
        out.append(NSAttributedString(string: "\u{2009}", attributes: [.paragraphStyle: paragraph]))
        out.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: out.length))
        return out
    }
}
