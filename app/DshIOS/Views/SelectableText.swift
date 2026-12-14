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

/// Tracks selection across the separate text views in the chat timeline.
@MainActor
final class ActiveTextSelectionCoordinator: NSObject, UIGestureRecognizerDelegate {
    static let shared = ActiveTextSelectionCoordinator()
    private weak var activeView: UITextView?
    private var outsideTap: UITapGestureRecognizer?

    func didSelect(in view: UITextView) {
        guard activeView !== view else { return }
        let previous = activeView
        activeView = view
        if let previous { reset(previous) }
        detachOutsideTap()
        guard let window = view.window else { return }
        let tap = UITapGestureRecognizer(target: self, action: #selector(didTapToDismiss(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        window.addGestureRecognizer(tap)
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
        view.selectedTextRange = nil
        for interaction in view.interactions {
            (interaction as? UIEditMenuInteraction)?.dismissMenu()
        }
        if view.isFirstResponder {
            view.resignFirstResponder()
        }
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
    var expandToProposedWidth: Bool = true
    var lineLimit: Int? = nil
    var selectionTint: UIColor? = nil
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
        view.isSelectable = true
        view.isScrollEnabled = false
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
        #if DEBUG && targetEnvironment(simulator)
        view.witnessStudyFraction()
        #endif
        coordinator.lastSignature = signature
        coordinator.lastRenderInputs = renderInputs
        return view
    }

    func updateUIView(_ view: SizingTextView, context: Context) {
        context.coordinator.menuContext = menuContext
        context.coordinator.onOpenURL = onOpenURL
        let desiredTint = selectionTint ?? (UIColor(named: "Ink") ?? .label)
        if view.tintColor != desiredTint {
            view.tintColor = desiredTint
        }
        let targetLines = lineLimit ?? 0
        if view.textContainer.maximumNumberOfLines != targetLines {
            view.textContainer.maximumNumberOfLines = targetLines
            view.textContainer.lineBreakMode = lineLimit != nil ? .byTruncatingTail : .byWordWrapping
            context.coordinator.cachedSize = nil
            view.invalidateIntrinsicContentSize()
        }
        // Only rewrite `attributedText` when the rendered content or appearance actually changed,
        // so active selection handles and the Liquid Glass edit menu never reset or stutter mid-drag.
        if context.coordinator.lastSignature != signature || context.coordinator.lastRenderInputs != renderInputs {
            ActiveTextSelectionCoordinator.shared.clearSelection(in: view)
            context.coordinator.lastSignature = signature
            context.coordinator.lastRenderInputs = renderInputs
            context.coordinator.cachedSize = nil
            view.attributedText = attributedText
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
        if let cached = coordinator.cachedSize,
           cached.signature == signature,
           cached.renderInputs == renderInputs,
           cached.width == width,
           cached.expand == expandToProposedWidth {
            return cached.size
        }
        let fitted = view.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        let size = CGSize(
            width: expandToProposedWidth ? width : min(ceil(fitted.width), width),
            height: ceil(fitted.height)
        )
        coordinator.cachedSize = (signature, renderInputs, width, expandToProposedWidth, size)
        return size
    }

    final class SizingTextView: UITextView {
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
            configureEnclosingScrollView()
        }

        /// Deliver touches to the text immediately. UIKit owns the selection recognizers.
        private func configureEnclosingScrollView() {
            var current = superview
            while let parent = current {
                if let scrollView = parent as? UIScrollView, scrollView.isScrollEnabled {
                    if scrollView.delaysContentTouches {
                        scrollView.delaysContentTouches = false
                    }
                    break
                }
                current = parent.superview
            }
        }

        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            if result {
                selectedTextRange = nil
                ActiveTextSelectionCoordinator.shared.didClear(in: self)
            }
            return result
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
        var lastSignature: String = ""
        var lastRenderInputs: SelectableMarkdownBuilder.RenderInputs?
        var cachedSize: (signature: String, renderInputs: SelectableMarkdownBuilder.RenderInputs?, width: CGFloat, expand: Bool, size: CGSize)?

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
            let safeRange = NSIntersectionRange(range, NSRange(location: 0, length: nsText.length))
            let selected = safeRange.length > 0 ? nsText.substring(with: safeRange) : ""
            let trimmedSelected = selected.trimmingCharacters(in: .whitespacesAndNewlines)

            let finishAction: () -> Void = { [weak textView] in
                if let textView { ActiveTextSelectionCoordinator.shared.clearSelection(in: textView) }
            }

            // 1. 「复制」 (replaces system 「拷贝」) + 「全选」
            let copyPayload = trimmedSelected.isEmpty
                ? (menuContext.fullText.isEmpty ? (nsText as String) : menuContext.fullText)
                : selected
            let copyAction = UIAction(title: String(localized: "复制"), image: UIImage(systemName: "doc.on.doc")) { _ in
                copyToPasteboard(copyPayload)
                finishAction()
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
                    messageItems.append(UIAction(title: String(localized: "引用"), image: UIImage(systemName: "quote.opening")) { _ in
                        finishAction()
                        quote(quotePayload)
                    })
                }
            }
            if let regenerate = menuContext.regenerate {
                messageItems.append(UIAction(title: String(localized: "重新生成"), image: UIImage(systemName: "arrow.clockwise")) { _ in
                    finishAction()
                    regenerate()
                })
            }
            if let shareText = menuContext.shareText {
                messageItems.append(UIAction(title: String(localized: "分享"), image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    finishAction()
                    presentShareSheet([shareText])
                })
            }
            if let md = menuContext.saveMarkdown {
                messageItems.append(UIAction(title: String(localized: "存为 Markdown 文件"), image: UIImage(systemName: "arrow.down.doc")) { _ in
                    finishAction()
                    let safe = md.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent(safe.isEmpty ? "reply" : safe)
                        .appendingPathExtension("md")
                    if (try? md.text.write(to: url, atomically: true, encoding: .utf8)) != nil {
                        presentShareSheet([url])
                    }
                })
            }
            if let shareImage = menuContext.shareImage {
                messageItems.append(UIAction(title: String(localized: "分享为图片"), image: UIImage(systemName: "photo.on.rectangle")) { _ in
                    finishAction()
                    shareImage()
                })
            }
            if let fork = menuContext.fork {
                messageItems.append(UIAction(title: String(localized: "从这里分叉"), image: UIImage(systemName: "arrow.triangle.branch")) { _ in
                    finishAction()
                    fork()
                })
            }
            if let openBot = menuContext.openBotDM {
                messageItems.append(UIAction(title: openBot.title, image: UIImage(systemName: "bubble.left")) { _ in
                    finishAction()
                    openBot.action()
                })
            }

            var sections: [UIMenuElement] = [standardGroup]
            if !messageItems.isEmpty {
                sections.append(UIMenu(title: "", options: .displayInline, children: messageItems))
            }
            if let usage = menuContext.usage {
                let usageAction = UIAction(title: usage.label, image: UIImage(systemName: "chart.bar")) { _ in
                    finishAction()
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
    /// The lookup bucket may collide. Equality must still verify the text, the effective
    /// file mapping and its owner before reusing attributed links or UIKit state.
    struct RenderInputs: Equatable {
        let source: String
        let linksFiles: Bool
        let fileMentions: [String: String]
        let scope: FileLinkScope?
        let dark: Bool
    }

    struct BuiltResult {
        let attributed: NSAttributedString
        let signature: String
        let inputs: RenderInputs
    }

    private final class CacheBox: NSObject {
        let result: BuiltResult
        init(_ result: BuiltResult) { self.result = result }
    }

    private static let cache: NSCache<NSString, CacheBox> = {
        let c = NSCache<NSString, CacheBox>()
        c.countLimit = 256
        return c
    }()

    static func buildCached(
        cacheKey: String,
        source: String,
        blocks: [MarkdownBlock],
        dark: Bool,
        linksFiles: Bool,
        fileMentions: [String: String],
        scope: FileLinkScope?
    ) -> BuiltResult {
        let isRemote = scope?.isRemote == true
        let inputs = RenderInputs(
            source: source, linksFiles: linksFiles, fileMentions: linksFiles ? fileMentions : [:],
            scope: (linksFiles || isRemote) ? scope : nil, dark: dark
        )
        let key = cacheKey as NSString
        if let hit = cache.object(forKey: key), hit.result.inputs == inputs {
            return hit.result
        }
        var attachments = 0
        var pendingAttachments = false
        let attributed = build(
            blocks: blocks,
            dark: dark,
            linksFiles: linksFiles,
            fileMentions: fileMentions,
            isRemote: isRemote,
            attachmentCount: &attachments,
            pendingAttachments: &pendingAttachments
        )
        let signature = "\(cacheKey)|\(attributed.length)|\(attachments)"
        let built = BuiltResult(attributed: attributed, signature: signature, inputs: inputs)
        if !pendingAttachments {
            cache.setObject(CacheBox(built), forKey: key)
        }
        return built
    }

    static func build(
        blocks: [MarkdownBlock],
        dark: Bool,
        linksFiles: Bool,
        fileMentions: [String: String],
        isRemote: Bool
    ) -> NSAttributedString {
        var attachments = 0
        var pendingAttachments = false
        return build(
            blocks: blocks,
            dark: dark,
            linksFiles: linksFiles,
            fileMentions: fileMentions,
            isRemote: isRemote,
            attachmentCount: &attachments,
            pendingAttachments: &pendingAttachments
        )
    }

    private static func build(
        blocks: [MarkdownBlock],
        dark: Bool,
        linksFiles: Bool,
        fileMentions: [String: String],
        isRemote: Bool,
        attachmentCount: inout Int,
        pendingAttachments: inout Bool
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let ink = UIColor(named: "Ink") ?? .label
        let secondary = UIColor(named: "TextSecondary") ?? .secondaryLabel
        let bubble = UIColor(named: "Bubble") ?? .secondarySystemFill

        for (blockIndex, block) in blocks.enumerated() {
            let isLastBlock = blockIndex == blocks.count - 1
            switch block {
            case .heading(let level, let text):
                let style: UIFont.TextStyle = level == 1 ? .title2 : level == 2 ? .title3 : .headline
                let baseFont = boldFont(for: style)
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 4
                para.paragraphSpacingBefore = blockIndex > 0 ? 4 : 0
                para.paragraphSpacing = isLastBlock ? 0 : 10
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
                    attachmentCount: &attachmentCount,
                    pendingAttachments: &pendingAttachments
                ))
                if !isLastBlock {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
                }

            case .paragraph(let text):
                let baseFont = UIFont.preferredFont(forTextStyle: .body)
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 4
                para.paragraphSpacing = isLastBlock ? 0 : 10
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
                    attachmentCount: &attachmentCount,
                    pendingAttachments: &pendingAttachments
                ))
                if !isLastBlock {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
                }

            case .list(let items, let ordered):
                let baseFont = UIFont.preferredFont(forTextStyle: .body)
                let markerFont = UIFont.monospacedDigitSystemFont(ofSize: baseFont.pointSize, weight: .regular)
                for (itemIdx, item) in items.enumerated() {
                    let isLastItem = itemIdx == items.count - 1
                    let indent = CGFloat(item.indent) * 14
                    let marker = item.checked.map { $0 ? "☑︎ " : "☐ " } ?? (ordered ? "\(item.number ?? itemIdx + 1). " : "• ")
                    let para = NSMutableParagraphStyle()
                    para.lineSpacing = 4
                    para.firstLineHeadIndent = indent
                    para.headIndent = indent + 16
                    para.paragraphSpacing = isLastItem ? (isLastBlock ? 0 : 10) : 4

                    out.append(NSAttributedString(string: marker, attributes: [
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
                        attachmentCount: &attachmentCount,
                        pendingAttachments: &pendingAttachments
                    ))
                    if !(isLastItem && isLastBlock) {
                        out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
                    }
                }

            case .quote(let text):
                let baseFont = UIFont.preferredFont(forTextStyle: .body)
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 4
                para.firstLineHeadIndent = 10
                para.headIndent = 10
                para.paragraphSpacing = isLastBlock ? 0 : 10
                out.append(NSAttributedString(string: "▎ ", attributes: [
                    .font: baseFont,
                    .foregroundColor: UIColor(named: "Stroke") ?? .separator,
                    .paragraphStyle: para,
                ]))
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
                    attachmentCount: &attachmentCount,
                    pendingAttachments: &pendingAttachments
                ))
                if !isLastBlock {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: para]))
                }

            default:
                break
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

    private static func boldFont(for style: UIFont.TextStyle) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: style)
        if let desc = base.fontDescriptor.withSymbolicTraits(.traitBold) {
            return UIFont(descriptor: desc, size: base.pointSize)
        }
        return base
    }

    private static func fontWithTraits(_ base: UIFont, bold: Bool, italic: Bool, code: Bool) -> UIFont {
        if code {
            let size = UIFont.preferredFont(forTextStyle: .callout).pointSize
            return UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular)
        }
        var traits = base.fontDescriptor.symbolicTraits
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        if let desc = base.fontDescriptor.withSymbolicTraits(traits) {
            return UIFont(descriptor: desc, size: base.pointSize)
        }
        return base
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
        attachmentCount: inout Int,
        pendingAttachments: inout Bool
    ) -> NSAttributedString {
        var source = MarkdownCache.inline(text)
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
                        for (idx, piece) in math.picture(dark: dark).parts.enumerated() {
                            if idx > 0 {
                                result.append(NSAttributedString(string: "\u{200B}", attributes: [.font: baseFont, .paragraphStyle: paragraph]))
                            }
                            let rendered = math.tinted ? piece.withTintColor(textColor, renderingMode: .alwaysOriginal) : piece
                            let att = NSTextAttachment()
                            att.image = rendered
                            att.bounds = CGRect(x: 0, y: -math.descent, width: piece.size.width, height: piece.size.height)
                            let attStr = NSMutableAttributedString(attachment: att)
                            attStr.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: attStr.length))
                            result.append(attStr)
                            attachmentCount += 1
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
                .font: fontWithTraits(baseFont, bold: isBold, italic: isItalic, code: isCode),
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
