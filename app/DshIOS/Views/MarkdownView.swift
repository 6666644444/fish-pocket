import SwiftUI

private extension IntelligentLayout.Rejection {
    var notice: String {
        switch self {
        case .version: String(localized: "此内容需要新版客户端，已显示文字说明。")
        case .component: String(localized: "不支持此组件，已显示文字说明。")
        case .formula: String(localized: "公式未通过校验，已显示文字说明。")
        case .budget: String(localized: "内容超过安全显示限制。")
        case .incomplete: String(localized: "组件未完整生成。")
        case .malformed: String(localized: "组件数据有误，请参考回复中的文字。")
        case .interrupted: String(localized: "回复未完成，交互已停用。")
        }
    }
}

/// Keep the timeline's eager row geometry, but build the chart, controls and
/// decoded presentation only as a card approaches the visible area.
struct InlineCardViewport<Content: View>: View {
    @Environment(\.timelineScroll) private var timeline
    @ScaledMetric(relativeTo: .body) private var estimate: CGFloat = 196
    @State private var mounted = false
    @State private var measuredHeight: CGFloat?
    @State private var slot = IntelligentLayoutState.Slot()
    @ViewBuilder let content: (IntelligentLayoutState.Slot) -> Content

    var body: some View {
        if timeline == TimelineScroll() {
            // Standalone hosts (including sizeThatFits) have no scrolling viewport.
            content(slot)
        } else {
            let top = timeline.top
            let height = timeline.height
            VStack(alignment: .leading, spacing: 0) {
                if mounted {
                    VStack(alignment: .leading, spacing: 0) { content(slot) }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { size in
                            if size.isFinite, size > 0 { measuredHeight = size }
                        }
                } else {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(Palette.field.opacity(0.32))
                        .frame(maxWidth: .infinity)
                        .frame(height: measuredHeight ?? estimate)
                        .accessibilityHidden(true)
                }
            }
            .onGeometryChange(for: InlineCardProximity.self) { proxy in
                InlineCardProximity(frame: proxy.frame(in: .global), top: top, viewport: height)
            } action: { proximity in
                switch proximity {
                case .load: mounted = true
                case .keep: break
                case .release: mounted = false
                }
            }
        }
    }
}

/// Block-level Markdown for assistant replies: headings, paragraphs, lists,
/// quotes, fenced code, tables, rules, formulas and images of files. Inline
/// styling (bold, code, links) comes from Foundation's Markdown parser.
struct MarkdownView: View {
    let text: String
    /// Streaming text changes every frame; caching each version would only evict finished replies.
    var cached = true
    /// A closing message: inline code naming a file the turn produced links to it (C-24).
    var linksFiles = false
    /// Off while streaming or rendering to a snapshot image; on in finished replies for Claude-style inline selection.
    var selectable = true
    /// Passed only by trusted assistant timeline rows, never by user text or file previews.
    var intelligentScope: String? = nil
    var persistIntelligentState = false
    var intelligentSummaries = false
    @State private var streamParser = MarkdownStreamParser()
    @State private var liveText = SelectableMarkdownBuilder.LivePrefix()
    @Environment(\.fileMentions) private var fileMentions
    /// A remote session: code spans naming a file on the computer open it, as in its own clients.
    @Environment(\.fileLinkScope) private var linkScope
    /// Formulas are drawn at the text's size, so they are redrawn when it changes.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight
    /// A formula with colours of its own is drawn for each.
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.drawnAsPicture) private var drawnAsPicture
    @Environment(\.messageMenuContext) private var menuContext
    @Environment(\.openURL) private var openURL

    private var readingStyle: MarkdownReadingStyle {
        MarkdownReadingStyle(dynamicTypeSize: dynamicTypeSize, boldText: legibilityWeight == .bold)
    }

    private enum BlockGroup {
        case text([MarkdownBlock])
        case custom(MarkdownBlock, Int)

        var firstBlock: MarkdownBlock {
            switch self {
            case .text(let blocks): return blocks[0] // groupTextBlocks never appends an empty run.
            case .custom(let block, _): return block
            }
        }
        var lastBlock: MarkdownBlock? {
            switch self {
            case .text(let blocks): return blocks.last
            case .custom(let block, _): return block
            }
        }
    }

    private var useInlineUITextView: Bool {
        !drawnAsPicture && (selectable || (!cached && !intelligentSummaries))
    }

    var body: some View {
        let blocks = cached ? MarkdownCache.blocks(text) : streamParser.blocks(for: text)
        let lastIndex = blocks.count - 1
        VStack(alignment: .leading, spacing: 0) {
            if useInlineUITextView {
                let groups = Self.groupTextBlocks(blocks)
                let hasSelectableProse = groups.contains { if case .text = $0 { true } else { false } }
                ForEach(Array(groups.enumerated()), id: \.offset) { groupIndex, group in
                    let previous = groupIndex == 0 ? nil : groups[groupIndex - 1].lastBlock
                    let gap = readingStyle.gap(from: previous, to: group.firstBlock)
                    switch group {
                    case .text(let run):
                        selectableTextGroup(run, groupIndex: groupIndex, isLast: groupIndex + 1 == groups.count)
                            .padding(.top, gap)
                    case .custom(let block, let index):
                        view(for: block, useCache: cached || index < lastIndex, blockIndex: index,
                             addCardMenu: !hasSelectableProse && cached)
                            .padding(.top, gap)
                    }
                }
            } else {
                ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                    view(for: block, useCache: cached || index < lastIndex, blockIndex: index)
                        .padding(.top, readingStyle.gap(from: index == 0 ? nil : blocks[index - 1], to: block))
                }
            }
        }
        .font(.body)
        .lineSpacing(readingStyle.lineSpacing)
        .foregroundStyle(Palette.ink)
        .modifier(TextSelecting(enabled: selectable && !useInlineUITextView))
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: cached) { _, finished in
            if finished { streamParser.reset(); liveText.reset() }
        }
        .onDisappear { streamParser.reset(); liveText.reset() }
    }

    private func selectableTextGroup(_ blocks: [MarkdownBlock], groupIndex: Int, isLast: Bool) -> some View {
        let dark = colorScheme == .dark
        let isRemote = linkScope?.isRemote == true
        let mentionsHash = linksFiles ? fileMentions.hashValue : 0
        let scopeHash = (linksFiles || isRemote) ? (linkScope?.sessionId.hashValue ?? 0) : 0
        // A sealed group is independent of later tokens. Source equality is verified
        // against the actual blocks and link scope, even on a cache-key collision.
        let source = cached ? text : ""
        let cacheKey = "\(source.hashValue)|\(source.utf8.count)|\(groupIndex)|\(blocks.count)|\(dark)|\(dynamicTypeSize)|\(readingStyle.boldText)|\(linksFiles)|\(mentionsHash)|\(scopeHash)|\(isRemote)"
        let built = SelectableMarkdownBuilder.buildCached(
            cacheKey: cacheKey,
            source: source,
            blocks: blocks,
            dark: dark,
            linksFiles: linksFiles,
            fileMentions: fileMentions,
            scope: linkScope, style: readingStyle,
            livePrefix: !cached && isLast ? liveText : nil
        )
        var effectiveMenu = menuContext
        if effectiveMenu.fullText.isEmpty {
            effectiveMenu.fullText = text
        }
        let native = InlineSelectableTextView(
            attributedText: built.attributed,
            signature: built.signature,
            menuContext: effectiveMenu,
            renderInputs: built.inputs,
            streamingPrefix: built.streamingPrefix,
            expandToProposedWidth: true,
            allowsSelection: selectable && cached,
            quoteRanges: built.quoteRanges,
            onOpenURL: { url in openURL(url) }
        )
        return FittingProse(native: native, minimumWidth: built.minimumWidth)
    }

    /// Keep ordinary text and short inline formulas in one directly sized
    /// TextKit view. A ScrollView cannot supply a reliable container width
    /// during the first sizeThatFits pass. Measure its parent independently.
    private struct FittingProse: View {
        let native: InlineSelectableTextView
        let minimumWidth: CGFloat
        @State private var available: CGFloat = 0

        var body: some View {
            Group {
                if minimumWidth > 0, available > 0, minimumWidth > available {
                    SidewaysScroll {
                        native.frame(width: minimumWidth).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    native
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if width.isFinite, width > 0 { available = width }
            }
        }
    }

    private static func groupTextBlocks(_ blocks: [MarkdownBlock]) -> [BlockGroup] {
        var groups: [BlockGroup] = []
        var buffer: [MarkdownBlock] = []
        let flush = {
            if !buffer.isEmpty {
                groups.append(.text(buffer))
                buffer.removeAll(keepingCapacity: true)
            }
        }
        for (index, block) in blocks.enumerated() {
            switch block {
            case .heading, .list, .quote:
                buffer.append(block)
            case .paragraph(let text) where MiniAppCard.linkedApp(text) == nil:
                buffer.append(block)
            default:
                flush()
                groups.append(.custom(block, index))
            }
        }
        flush()
        return groups
    }

    static func layoutShareSummary(_ code: String) -> String? {
        guard let fallback = IntelligentLayout.cachedDecode(code)?.fallback else { return nil }
        // A credential masked in ordinary prose must also be masked after JSON decoding.
        return SecretMask.masked(fallback) ?? fallback
    }

    /// A rejected quiz still has a plain-text fallback. Separate only a clear
    /// sequence of option markers. Do not infer answers or reparse card data.
    static func readableQuizSummary(_ source: String) -> String {
        guard source.contains("A"), source.contains("B"), !source.contains(where: { $0.isNewline }),
              let regex = try? NSRegularExpression(pattern: #"(?<=[：:；;。])[ \t]*([A-H](?=[ .、．\t\u4e00-\u9fff])|答案[：:])"#)
        else { return source }
        let matches = regex.matches(in: source, range: NSRange(source.startIndex..., in: source))
        let text = source as NSString
        let options = matches.filter { text.substring(with: $0.range(at: 1)).count == 1 }
        guard options.count >= 3, options.count <= 8,
              options.map({ text.substring(with: $0.range(at: 1)) }) == Array(["A","B","C","D","E","F","G","H"].prefix(options.count))
        else { return source }
        let result = NSMutableString(string: source)
        for match in matches.reversed() {
            let gap = NSRange(location: match.range.location, length: match.range(at: 1).location - match.range.location)
            result.replaceCharacters(in: gap, with: "\n")
        }
        return result as String
    }

    private func selectableLayoutSummary(_ summary: String) -> some View {
        var menu = menuContext
        if menu.fullText.isEmpty { menu.fullText = summary }
        let font = UIFont.preferredFont(forTextStyle: .footnote)
        return InlineSelectableTextView(
            attributedText: NSAttributedString(string: summary, attributes: [.font: font, .foregroundColor: UIColor(Palette.secondary)]),
            signature: "inline-summary|\(dynamicTypeSize)|\(colorScheme)|\(summary)",
            menuContext: menu
        )
    }

    private var pendingLayout: some View {
        Label("正在整理可视内容", systemImage: "rectangle.3.group")
            .font(.footnote).foregroundStyle(Palette.secondary)
            .frame(minHeight: 44, alignment: .leading)
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock, useCache: Bool, blockIndex: Int, addCardMenu: Bool = false) -> some View {
        switch block {
        case .heading(let level, let text):
            flowing(text, level == 1 ? .title2 : level == 2 ? .title3 : .headline, useCache: useCache)
                .font(Font(readingStyle.heading(level)))
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            if let linked = MiniAppCard.linkedApp(text) {
                MiniAppCard(id: linked.id, title: linked.title)
            } else {
                flowing(text, useCache: useCache)
            }
        case .list(let items, _):
            let markers = readingStyle.markers(for: items)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    let marker = markers[index]
                    HStack(alignment: .firstTextBaseline, spacing: readingStyle.space(6)) {
                        Text(verbatim: marker.text)
                            .font(Font(readingStyle.markerFont))
                            .foregroundStyle(Palette.secondary)
                            .frame(width: max(1, marker.content - marker.leading - readingStyle.space(6)), alignment: .trailing)
                        flowing(item.text, useCache: useCache || index < items.count - 1)
                    }
                    .padding(.leading, marker.leading)
                    .padding(.top, marker.gapBefore)
                }
            }
        case .quote(let text):
            HStack(spacing: readingStyle.space(8)) {
                RoundedRectangle(cornerRadius: 1.5).fill(Palette.stroke).frame(width: 3)
                flowing(text, useCache: useCache).foregroundStyle(Palette.secondary)
            }
        case .intelligentLayout(let code, let closed, let endsAtEOF, let ordinal):
            if intelligentSummaries {
                if intelligentScope != nil && !drawnAsPicture {
                    Label(IntelligentLayout.Rejection.interrupted.notice, systemImage: "pause.circle")
                        .font(.footnote).foregroundStyle(Palette.secondary)
                }
                if let summary = Self.layoutShareSummary(code) {
                    if addCardMenu { selectableLayoutSummary(summary) }
                    else { Text(verbatim: summary) }
                } else {
                    Text("此卡片无法显示，请参考回复中的文字。")
                }
            } else if let intelligentScope, !drawnAsPicture {
                if !cached && endsAtEOF {
                    pendingLayout
                } else {
                    InlineCardViewport { slot in
                        let presentation = IntelligentLayout.presentation(
                            code, closed: closed, endsAtEOF: endsAtEOF, ordinal: ordinal, streaming: !cached
                        )
                        switch presentation {
                        case .pending:
                            pendingLayout
                        case .ready(let root, let summary):
                            let key = persistIntelligentState ? "\(intelligentScope):\(blockIndex)" : nil
                            IntelligentLayoutCard(root: root, stateKey: key, slot: slot)
                                .disabled(!persistIntelligentState)
                            if addCardMenu && persistIntelligentState {
                                selectableLayoutSummary(SecretMask.masked(summary) ?? summary)
                            }
                        case .fallback(let summary, let reason):
                            VStack(alignment: .leading, spacing: readingStyle.space(5)) {
                                Label(reason.notice, systemImage: "info.circle")
                                    .font(.footnote).foregroundStyle(Palette.secondary)
                                    .accessibilityIdentifier("firefly.layout.fallback." + reason.rawValue)
                                if let summary {
                                    let safe = Self.readableQuizSummary(SecretMask.masked(summary) ?? summary)
                                    if addCardMenu { selectableLayoutSummary(safe) }
                                    else { Text(verbatim: safe).textSelection(.enabled) }
                                }
                            }
                        }
                    }
                }
            } else {
                CodeBlockView(language: IntelligentLayout.language, code: code)
            }
        case .code(let language, let code):
            if language == "schemaJson", let node = LegacyLayout.parse(code) {
                GenUIView(node: node)
            } else {
                CodeBlockView(language: language, code: code)
            }
        case .table(let rows):
            MarkdownTable(rows: rows, style: readingStyle) { value, index in
                inline(value, .callout, useCache: useCache || index < rows.count - 1)
            }
        case .rule:
            Divider()
        case .math(let latex):
            MathBlockView(latex: latex)
        case .image(let alt, let destination):
            if let url = MarkdownBlock.imageLink(destination) {
                ExternalReplyImage(url: url, alt: alt)
            } else {
                ReplyImage(alt: alt, destination: destination)
            }
        }
    }

    /// Running text, as `inline`. A formula that no line can hold (nowhere in it to break) would run
    /// past the edge, cut off: then the passage is set as wide as that formula and scrolls sideways,
    /// as a table or a displayed formula too wide for the screen does.
    @ViewBuilder
    private func flowing(_ text: String, _ style: UIFont.TextStyle = .body, useCache: Bool) -> some View {
        let content = useCache ? MarkdownCache.inline(text) : MarkdownCache.render(text)
        let widest = MathText.widest(content, size: readingStyle.preferred(style).pointSize, dark: colorScheme == .dark)
        if widest == 0 {
            inline(content, style)
        } else {
            ViewThatFits(in: .horizontal) {
                inline(content, style).frame(idealWidth: widest, alignment: .leading)
                SidewaysScroll {
                    inline(content, style).frame(width: widest, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func inline(_ text: String, _ style: UIFont.TextStyle = .body, useCache: Bool) -> some View {
        inline(useCache ? MarkdownCache.inline(text) : MarkdownCache.render(text), style)
    }

    private func inline(_ content: AttributedString, _ style: UIFont.TextStyle) -> some View {
        var string = content
        if linksFiles && !fileMentions.isEmpty { string = Self.linkMentions(string, fileMentions) }
        if linkScope?.isRemote == true { string = Self.linkRemotePaths(string) }
        // Links are blue, as in every chat app; the app's own tint is the text's ink.
        return MathText.text(string, size: readingStyle.preferred(style).pointSize, dark: colorScheme == .dark, linkMarks: true)
            .tint(Palette.link)
    }

    /// Links code spans that exactly name a path or its unique basename.
    private static func linkMentions(_ source: AttributedString, _ mentions: [String: String]) -> AttributedString {
        var string = source
        for run in source.runs where run.inlinePresentationIntent?.contains(.code) == true && run.link == nil {
            let value = String(source[run.range].characters).replacingOccurrences(of: "\n", with: " ")
            if let path = mentions[value] {
                string[run.range].link = LinkTarget.fileURL(path)
                string[run.range].backgroundColor = nil
            }
        }
        return string
    }
}

extension MarkdownView {
    static func linkMentionsPublic(_ source: AttributedString, _ mentions: [String: String]) -> AttributedString {
        linkMentions(source, mentions)
    }

    /// Code spans that name a file on a remote session's computer (`` `out/报告.docx` ``) link to it.
    static func linkRemotePaths(_ source: AttributedString) -> AttributedString {
        var string = source
        for run in source.runs where run.inlinePresentationIntent?.contains(.code) == true && run.link == nil {
            let value = String(source[run.range].characters)
            guard let reference = RemoteFileLinks.reference(code: value), let url = RemoteFileLinks.url(reference) else { continue }
            string[run.range].link = url
            string[run.range].backgroundColor = nil
        }
        return string
    }
}

/// A horizontal scroll view offers unbounded width. Resolve column widths
/// first, then measure and place each cell with the very same width. Measuring
/// a row at its single-line ideal height clips or overlaps wrapped link text.
struct MarkdownTableLayout: Layout {
    let columns: Int
    let widthLimit: CGFloat
    let columnGap: CGFloat
    let rowInset: CGFloat

    struct Metrics {
        var widths: [CGFloat]
        var heights: [CGFloat]
        var size: CGSize
    }

    // The page bounds the cell count. Separators follow the row-major cells.
    let rows: Int

    func measure(_ fitting: (Int, CGFloat) -> CGSize) -> Metrics {
        var widths = Array(repeating: CGFloat(1), count: columns)
        for i in 0..<(rows * columns) {
            // Let an indivisible run wider than the cap extend the scroller.
            let w = ceil(fitting(i, widthLimit).width)
            widths[i % columns] = max(widths[i % columns], w)
        }
        var heights = Array(repeating: CGFloat.zero, count: rows)
        for i in 0..<(rows * columns) {
            let h = ceil(fitting(i, widths[i % columns]).height)
            heights[i / columns] = max(heights[i / columns], h)
        }
        return Metrics(widths: widths, heights: heights, size: CGSize(
            width: widths.reduce(0, +) + columnGap * CGFloat(columns - 1),
            height: heights.reduce(0, +) + (2 * rowInset + 1) * CGFloat(rows - 1)
        ))
    }

    private func metrics(_ subviews: Subviews) -> Metrics? {
        guard subviews.count == rows * columns + rows - 1 else { return nil }
        return measure { i, width in subviews[i].sizeThatFits(ProposedViewSize(width: width, height: nil)) }
    }

    func makeCache(subviews: Subviews) -> Metrics? { nil }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics?) -> CGSize {
        // Streaming can grow a cell without changing the number or IDs of views.
        cache = metrics(subviews)
        return cache?.size ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics?) {
        guard subviews.count == rows * columns + rows - 1 else { return }
        if cache?.widths.count != columns || cache?.heights.count != rows { cache = metrics(subviews) }
        guard let cache else { return }
        var y = bounds.minY
        for row in 0..<rows {
            var x = bounds.minX
            for column in 0..<columns {
                let width = cache.widths[column]
                subviews[row * columns + column].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: nil)
                )
                x += width + columnGap
            }
            y += cache.heights[row]
            if row + 1 < rows {
                y += rowInset
                subviews[rows * columns + row].place(
                    at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: cache.size.width, height: 1)
                )
                y += 1 + rowInset
            }
        }
    }
}

private struct MarkdownTable<Cell: View>: View {
    let rows: [[String]]
    let style: MarkdownReadingStyle
    let cell: (String, Int) -> Cell
    @Environment(\.drawnAsPicture) private var picture
    @State private var requested = 0

    var body: some View {
        if let page = MarkdownBlock.TablePage(rows: rows, requested: requested),
           !picture || page.count == 1 {
            VStack(alignment: .leading, spacing: 4) {
                if picture {
                    grid(page)
                } else {
                    SidewaysScroll {
                        scrollingTable(page)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if page.count > 1 {
                    navigation(page)
                }
            }
        } else {
            // A picture cannot turn pages. Preserve all data in one wrapping
            // text view. Wide tables on screen also retain expand and copy.
            let text = rows.map { "| " + $0.joined(separator: " | ") + " |" }.joined(separator: "\n")
            if picture {
                Text(verbatim: text)
                    .font(.system(.footnote, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                CodeBlockView(language: "markdown", code: text)
            }
        }
    }

    private func scrollingTable(_ page: MarkdownBlock.TablePage) -> some View {
        let count = page.rowIndices.count
        return MarkdownTableLayout(columns: page.columns, widthLimit: style.tableCellWidth,
                                   columnGap: style.tableCellPadding * 1.5, rowInset: style.space(8), rows: count) {
            ForEach(0..<(count * page.columns), id: \.self) { i in
                let index = page.rowIndices[i / page.columns]
                let column = i % page.columns
                let row = rows[index]
                cell(column < row.count ? row[column] : "", index)
                    .font(index == 0 ? .callout.weight(.semibold) : .callout)
                    .lineSpacing(style.tableLineSpacing)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(index == 0 ? .isHeader : [])
            }
            ForEach(0..<(count - 1), id: \.self) { row in
                Rectangle().fill(Color(uiColor: .separator)).opacity(row == 0 ? 1 : 0.55).frame(height: 1)
            }
        }
        .padding(.vertical, style.space(3))
        .padding(.horizontal, style.space(2))
    }

    private func grid(_ page: MarkdownBlock.TablePage) -> some View {
        Grid(alignment: .leading, horizontalSpacing: style.tableCellPadding * 1.5,
             verticalSpacing: style.space(8)) {
            ForEach(page.rowIndices, id: \.self) { index in
                let row = rows[index]
                GridRow {
                    ForEach(0..<page.columns, id: \.self) { column in
                        cell(column < row.count ? row[column] : "", index)
                            .font(index == 0 ? .callout.weight(.semibold) : .callout)
                            .lineSpacing(style.tableLineSpacing)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(index == 0 ? .isHeader : [])
                    }
                }
                if index != page.rowIndices.last {
                    Divider().opacity(index == 0 ? 1 : 0.55).gridCellUnsizedAxes(.horizontal)
                }
            }
        }
        .padding(.vertical, style.space(3))
        .padding(.horizontal, style.space(2))
    }

    private func navigation(_ page: MarkdownBlock.TablePage) -> some View {
        HStack(spacing: 8) {
            Button { requested = page.index - 1 } label: {
                Image(systemName: "chevron.backward").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("表格上一页")
            .disabled(page.index == 0)
            Text(verbatim: "\(page.index + 1) / \(page.count)")
                .font(.footnote).monospacedDigit().foregroundStyle(Palette.secondary)
            Button { requested = page.index + 1 } label: {
                Image(systemName: "chevron.forward").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("表格下一页")
            .disabled(page.index + 1 >= page.count)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
    }
}

private struct TextSelecting: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled { content.textSelection(.enabled) } else { content.textSelection(.disabled) }
    }
}

/// Produced paths and their basenames, for the closing message; an ambiguous name stays plain text.
enum FileMentions {
    static func make(_ paths: [String]) -> [String: String] {
        var mentions: [String: String] = [:]
        var ambiguous: Set<String> = []
        for path in Set(paths) {
            mentions[path] = path
            let name = URL(fileURLWithPath: path).lastPathComponent
            if name == path { continue }
            if mentions[name] != nil { ambiguous.insert(name) } else { mentions[name] = path }
        }
        ambiguous.forEach { mentions[$0] = nil }
        return mentions
    }
}

/// Parsed Markdown by source text. Lazy rows are rebuilt whenever they scroll back
/// into view, and parsing (above all `AttributedString(markdown:)`) is the costly part.
@MainActor
enum MarkdownCache {
    private final class Box<Value>: NSObject {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private static let blockCache: NSCache<NSString, Box<[MarkdownBlock]>> = {
        let cache = NSCache<NSString, Box<[MarkdownBlock]>>()
        cache.countLimit = 500
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private static let inlineCache: NSCache<NSString, Box<AttributedString>> = {
        let cache = NSCache<NSString, Box<AttributedString>>()
        cache.countLimit = 4000
        cache.totalCostLimit = 1024 * 1024
        return cache
    }()

    static func blocks(_ text: String) -> [MarkdownBlock] {
        let key = text as NSString
        if let hit = blockCache.object(forKey: key) { return hit.value }
        let blocks = MarkdownBlock.parse(text)
        let bytes = text.utf8.count
        if bytes <= 256 * 1024 { blockCache.setObject(Box(blocks), forKey: key, cost: bytes) }
        return blocks
    }

    static func inline(_ text: String) -> AttributedString {
        let key = text as NSString
        if let hit = inlineCache.object(forKey: key) { return hit.value }
        let value = render(text)
        let bytes = text.utf8.count
        if bytes <= 32 * 1024 { inlineCache.setObject(Box(value), forKey: key, cost: bytes) }
        return value
    }

    static func render(_ text: String) -> AttributedString {
        let math = MathSyntax.extract(text)
        var string = parse(math.masked)
        if !math.formulas.isEmpty {
            let marks = string.characters.indices.filter { string.characters[$0] == MathSyntax.placeholder }
            if marks.count == math.formulas.count {
                for (mark, formula) in zip(marks, math.formulas).reversed() {
                    string[mark..<string.characters.index(after: mark)][MathFormulaKey.self] = formula
                }
            } else {
                // Markdown swallowed a placeholder (a formula inside a link's address): no formulas then.
                string = parse(text)
            }
        }
        // Inline code: a shade behind it, as in the design's `spawn` chip.
        for run in string.runs where run.inlinePresentationIntent?.contains(.code) == true {
            string[run.range].backgroundColor = Palette.bubble
            string[run.range].font = .system(.callout, design: .monospaced)
        }
        BareLinks.link(&string)
        // A link is blue text on nothing, in the reply's own font, even an address written as code.
        for run in string.runs where run.link != nil {
            string[run.range].backgroundColor = nil
            string[run.range].font = nil
            if var intent = run.inlinePresentationIntent {
                intent.remove(.code)
                string[run.range].inlinePresentationIntent = intent
            }
        }
        return string
    }

    private static func parse(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// The session whose files relative links in a reply resolve against.
struct FileLinkScope: Equatable {
    let sessionId: String
    let root: String?
    /// A remote session's computer: its files are read from there, not from this phone's engine.
    var deviceId: String? = nil

    var isRemote: Bool { deviceId != nil }
}

extension EnvironmentValues {
    @Entry var fileLinkScope: FileLinkScope?
    @Entry var fileMentions: [String: String] = [:]
    /// Drawn into a picture (「分享为图片」): nothing scrolls or folds away, and nothing is there to tap.
    @Entry var drawnAsPicture = false
}

/// Where a conversation's web links open: its own browser (S-87), the page the agent drives too.
struct BrowserLinks: Equatable {
    /// The session the links are in; whose browser that is, `BrowserOwnership` says.
    let sessionId: String
    let origin: URL
    /// The workbench shows that browser beside the conversation, so the page opens there.
    var beside = false
    /// A group chat's links: its browser switches between the group's own and its members'.
    var roomId: String?
}

extension EnvironmentValues {
    @Entry var browserLinks: BrowserLinks?
}

/// Opens links tapped in replies the way the Web UI's chat does (C-23). In a
/// conversation, web links open in its own browser, as the Web UI's sidebar
/// browser: sign-ins made there count, and `localhost` is the engine on this
/// phone. Elsewhere (a remote session, a page with no conversation) they open
/// in an in-app Safari sheet. Either way the app stays in the foreground, so
/// servers started in the engine on 127.0.0.1 keep answering (switching to
/// Safari suspends the app and them).
/// File links open the file preview at their `#L24` / `#L24-L30` lines.
struct LinkOpening: ViewModifier {
    @Environment(\.fileLinkScope) private var scope
    @Environment(\.browserLinks) private var browserLinks
    @State private var target: LinkTarget?
    @State private var browser: BrowserModel?

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard let target = LinkTarget(url, scope: scope) else { return .systemAction }
                switch target {
                case .web(let url): open(url)
                case .app(let id): MiniAppPresenter.open(id)
                case .file: self.target = target
                }
                return .handled
            })
            // From here, not from the conversation: a link can be tapped in a sheet over it. A sheet,
            // not full screen: a glance at a page, with the chat still showing behind it.
            .sheet(isPresented: Binding(get: { browser != nil }, set: { if !$0 { browser = nil } })) {
                if let browser {
                    FullScreenBrowser(model: browser, roomId: browserLinks?.roomId) { self.browser = nil }
                        .presentationDragIndicator(.visible)
                }
            }
            .sheet(item: $target) { target in
                switch target {
                case .web, .app:
                    EmptyView()
                case .file(let path, let lines, let scope):
                    FilePreviewSheet(scope: scope, path: path, lines: lines)
                }
            }
    }

    /// The browser refuses the app's own address; that one, and every link outside a conversation, goes to Safari.
    private func open(_ url: URL) {
        guard let links = browserLinks, case .success = BrowserPage.parse(url.absoluteString, applicationOrigin: links.origin) else {
            InAppSafari.open(url)
            return
        }
        guard let app = EngineConnection.shared.app else {
            InAppSafari.open(url)
            return
        }
        if !links.beside { dismissKeyboard() }
        BrowserOwnership.open(links.sessionId, in: app) { model in
            // A tab of its own: the page the user or the agent had open stays as it was.
            model.openLink(url.absoluteString)
            if !links.beside { browser = model }
        }
    }
}

enum LinkTarget: Identifiable {
    case web(URL)
    case file(path: String, lines: ClosedRange<Int>?, scope: FileLinkScope)
    /// `fishapp://<id>`: an app of 我的应用.
    case app(String)

    var id: String {
        switch self {
        case .web(let url): url.absoluteString
        case .file(let path, let lines, _): "\(path)#\(lines.map { "\($0)" } ?? "")"
        case .app(let id): "app:\(id)"
        }
    }

    /// http(s) is a web page; a link without a scheme (the model writes paths
    /// relative to the working directory or absolute) or a file URL is a file.
    init?(_ url: URL, scope: FileLinkScope?) {
        switch url.scheme?.lowercased() {
        case "http", "https":
            self = .web(url)
        case MiniAppServer.scheme:
            guard let id = url.host(), !id.isEmpty else { return nil }
            self = .app(id)
        case nil, "file":
            guard let scope else { return nil }
            if scope.isRemote {
                guard let reference = RemoteFileLinks.reference(url) else { return nil }
                self = .file(path: reference.path, lines: reference.lines, scope: scope)
                return
            }
            let path = url.path(percentEncoded: false)
            guard !path.isEmpty else { return nil }
            self = .file(path: path, lines: Self.lines(url.fragment(percentEncoded: false)), scope: scope)
        case let scheme? where scheme.count == 1 && scope?.isRemote == true:
            // A Windows path on the computer (`C:\…`): the drive letter reads as a scheme.
            guard let scope, let reference = RemoteFileLinks.reference(url) else { return nil }
            self = .file(path: reference.path, lines: reference.lines, scope: scope)
        default:
            return nil
        }
    }

    /// A link to a file; `path` may be relative to the session's working directory.
    static func fileURL(_ path: String, line: Int? = nil) -> URL? {
        var components = URLComponents()
        components.scheme = "file"
        components.path = path
        components.fragment = line.map { "L\($0)" }
        return components.url
    }

    /// `L24` or `L24-L30`; anything else opens the file at the top.
    static func lines(_ fragment: String?) -> ClosedRange<Int>? {
        guard let fragment, fragment.hasPrefix("L") else { return nil }
        let bounds = fragment.split(separator: "-").map { Int($0.drop(while: { $0 == "L" })) }
        guard let start = bounds.first ?? nil, start > 0 else { return nil }
        let end = bounds.count > 1 ? bounds[1] ?? start : start
        return start...max(start, end)
    }
}

struct CodeBlockView: View {
    let language: String?
    let code: String
    @State private var copied = false
    @State private var expanded = false
    /// In a picture the code is whole and wraps, with nothing to tap.
    @Environment(\.drawnAsPicture) private var picture
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var cap: Int { picture ? .max : 24 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language?.isEmpty == false ? language! : "code").font(.caption).foregroundStyle(Palette.secondary)
                Spacer()
                if !picture {
                    Button {
                        copyToPasteboard(code)
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.caption).foregroundStyle(Palette.secondary).hitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制代码")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 2)
            .padding(.vertical, picture ? 10 : 0)
            let lines = MarkdownBlock.splitLines(code)
            // Long lines wrap, as in the web app, rather than scrolling sideways.
            Text(expanded || lines.count <= cap ? code : String(code[..<lines[cap - 1].endIndex]))
                // A size down in a picture.
                .font(.system(picture ? .footnote : .subheadline, design: .monospaced))
                .lineSpacing(MarkdownReadingStyle(dynamicTypeSize: dynamicTypeSize).codeLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, lines.count > cap ? 4 : 12)
            if lines.count > cap {
                Button { expanded.toggle() } label: {
                    Text(expanded ? "收起" : "展开全部（\(lines.count) 行）").font(.caption).foregroundStyle(Palette.secondary).hitTarget()
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 14)
            }
        }
        .background(Palette.field, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Wide content (a table, code) scrolls sideways on screen. In a picture it wraps instead: a
/// scroll view draws nothing into one.
struct SidewaysScroll<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.drawnAsPicture) private var picture

    var body: some View {
        if picture {
            content.fixedSize(horizontal: false, vertical: true)
        } else {
            ScrollView(.horizontal, showsIndicators: true) { content }
        }
    }
}
