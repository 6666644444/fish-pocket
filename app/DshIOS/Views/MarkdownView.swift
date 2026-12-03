import SwiftUI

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
    @Environment(\.fileMentions) private var fileMentions
    /// A remote session: code spans naming a file on the computer open it, as in its own clients.
    @Environment(\.fileLinkScope) private var linkScope
    /// Formulas are drawn at the text's size, so they are redrawn when it changes.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// A formula with colours of its own is drawn for each.
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.drawnAsPicture) private var drawnAsPicture
    @Environment(\.messageMenuContext) private var menuContext
    @Environment(\.openURL) private var openURL

    private enum BlockGroup {
        case text([MarkdownBlock])
        case custom(MarkdownBlock)
    }

    private var useInlineUITextView: Bool {
        selectable && cached && !drawnAsPicture
    }

    var body: some View {
        let blocks = cached ? MarkdownCache.blocks(text) : MarkdownBlock.parse(text)
        let lastIndex = blocks.count - 1
        VStack(alignment: .leading, spacing: 10) {
            if useInlineUITextView {
                let groups = Self.groupTextBlocks(blocks)
                ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                    switch group {
                    case .text(let run):
                        selectableTextGroup(run)
                    case .custom(let block):
                        view(for: block, useCache: true)
                    }
                }
            } else {
                ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                    view(for: block, useCache: cached || index < lastIndex)
                }
            }
        }
        .font(.body)
        .lineSpacing(4)
        .foregroundStyle(Palette.ink)
        .modifier(TextSelecting(enabled: selectable && !useInlineUITextView))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func selectableTextGroup(_ blocks: [MarkdownBlock]) -> some View {
        let dark = colorScheme == .dark
        let isRemote = linkScope?.isRemote == true
        let attributed = SelectableMarkdownBuilder.build(
            blocks: blocks,
            dark: dark,
            linksFiles: linksFiles,
            fileMentions: fileMentions,
            isRemote: isRemote
        )
        // Include rendered length + appearance + dynamic type so selection stays stable on unrelated ticks,
        // yet refreshes when favicons, KaTeX math attachments, color scheme, or font size change.
        var attachments = 0
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { val, _, _ in
            if val != nil { attachments += 1 }
        }
        let sig = "\(attributed.string.hashValue)|\(attributed.length)|\(attachments)|\(dark)|\(dynamicTypeSize)|\(linksFiles ? fileMentions.count : 0)|\(isRemote)"
        var effectiveMenu = menuContext
        if effectiveMenu.fullText.isEmpty {
            effectiveMenu.fullText = text
        }
        return InlineSelectableTextView(
            attributedText: attributed,
            signature: sig,
            menuContext: effectiveMenu,
            expandToProposedWidth: true,
            onOpenURL: { url in openURL(url) }
        )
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
        for block in blocks {
            switch block {
            case .heading, .list, .quote:
                buffer.append(block)
            case .paragraph(let text) where MiniAppCard.linkedApp(text) == nil:
                buffer.append(block)
            default:
                flush()
                groups.append(.custom(block))
            }
        }
        flush()
        return groups
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock, useCache: Bool) -> some View {
        switch block {
        case .heading(let level, let text):
            inline(text, level == 1 ? .title2 : level == 2 ? .title3 : .headline, useCache: useCache)
                .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .padding(.top, 4)
        case .paragraph(let text):
            if let linked = MiniAppCard.linkedApp(text) {
                MiniAppCard(id: linked.id, title: linked.title)
            } else {
                inline(text, useCache: useCache)
            }
        case .list(let items, let ordered):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.checked.map { $0 ? "☑︎" : "☐" } ?? (ordered ? "\(item.number ?? index + 1)." : "•"))
                            .foregroundStyle(Palette.secondary)
                            .monospacedDigit()
                        inline(item.text, useCache: useCache || index < items.count - 1)
                    }
                    .padding(.leading, CGFloat(item.indent) * 14)
                }
            }
        case .quote(let text):
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5).fill(Palette.stroke).frame(width: 3)
                inline(text, useCache: useCache).foregroundStyle(Palette.secondary)
            }
        case .code(let language, let code):
            if language == "schemaJson", let node = GenUIView.parse(code) {
                GenUIView(node: node)
            } else {
                CodeBlockView(language: language, code: code)
            }
        case .table(let rows):
            SidewaysScroll {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                inline(cell, .callout, useCache: useCache || index < rows.count - 1).font(index == 0 ? .callout.bold() : .callout)
                            }
                        }
                        if index == 0 { Divider() }
                    }
                }
                .padding(10)
                .background(Palette.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        case .rule:
            Divider()
        case .math(let latex):
            MathBlockView(latex: latex)
        case .image(let alt, let destination):
            ReplyImage(alt: alt, destination: destination)
        }
    }

    private func inline(_ text: String, _ style: UIFont.TextStyle = .body, useCache: Bool) -> some View {
        var string = useCache ? MarkdownCache.inline(text) : MarkdownCache.render(text)
        if linksFiles && !fileMentions.isEmpty { string = Self.linkMentions(string, fileMentions) }
        if linkScope?.isRemote == true { string = Self.linkRemotePaths(string) }
        // Links are blue, as in every chat app; the app's own tint is the text's ink.
        return MathText.text(string, size: UIFont.preferredFont(forTextStyle: style).pointSize, dark: colorScheme == .dark, linkMarks: true)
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
        return cache
    }()

    private static let inlineCache: NSCache<NSString, Box<AttributedString>> = {
        let cache = NSCache<NSString, Box<AttributedString>>()
        cache.countLimit = 4000
        return cache
    }()

    static func blocks(_ text: String) -> [MarkdownBlock] {
        let key = text as NSString
        if let hit = blockCache.object(forKey: key) { return hit.value }
        let blocks = MarkdownBlock.parse(text)
        blockCache.setObject(Box(blocks), forKey: key)
        return blocks
    }

    static func inline(_ text: String) -> AttributedString {
        let key = text as NSString
        if let hit = inlineCache.object(forKey: key) { return hit.value }
        let value = render(text)
        inlineCache.setObject(Box(value), forKey: key)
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
        linkify(&string)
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

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Foundation's parser only links `[text](url)` and `<url>`; replies
    /// usually print bare addresses (`http://localhost:5173`, often in inline
    /// code), so http(s) URLs not already linked become links too.
    private static func linkify(_ string: inout AttributedString) {
        let plain = String(string.characters)
        guard let detector, plain.range(of: "http", options: .caseInsensitive) != nil else { return }
        for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let url = match.url, let range = Range(match.range, in: plain),
                  plain[range].lowercased().hasPrefix("http://") || plain[range].lowercased().hasPrefix("https://") else { continue }
            let lower = string.characters.index(string.startIndex, offsetBy: plain.distance(from: plain.startIndex, to: range.lowerBound))
            let upper = string.characters.index(lower, offsetBy: plain[range].count)
            guard !string[lower..<upper].runs.contains(where: { $0.link != nil }) else { continue }
            string[lower..<upper].link = url
        }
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
                    FullScreenBrowser(model: browser) { self.browser = nil }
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
            let lines = code.components(separatedBy: "\n")
            // Long lines wrap, as in the web app, rather than scrolling sideways.
            Text(expanded || lines.count <= cap ? code : lines.prefix(cap).joined(separator: "\n"))
                // A size down in a picture.
                .font(.system(picture ? .footnote : .subheadline, design: .monospaced))
                .lineSpacing(2)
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
            ScrollView(.horizontal, showsIndicators: false) { content }
        }
    }
}

enum MarkdownBlock {
    struct Item { var text: String; var indent: Int; var checked: Bool?; var number: Int? }
    case heading(Int, String)
    case paragraph(String)
    case list([Item], ordered: Bool)
    case quote(String)
    case code(String?, String)
    case table([[String]])
    case rule
    /// `$$ … $$` or `\[ … \]` on lines of its own.
    case math(String)
    /// `![alt](path)` naming a file, as the engine's prompt tells the model to show one.
    case image(alt: String, destination: String)

    static func parse(_ source: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")[...]
        var paragraph: [String] = []

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }

        while let line = lines.first {
            lines = lines.dropFirst()
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix(3))
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                while let next = lines.first {
                    lines = lines.dropFirst()
                    if next.trimmingCharacters(in: .whitespaces).hasPrefix(fence) { break }
                    code.append(next)
                }
                blocks.append(.code(language.isEmpty ? nil : language, code.joined(separator: "\n")))
            } else if trimmed.isEmpty {
                flush()
            } else if let latex = MathSyntax.displayBlock(trimmed, &lines) {
                flush()
                blocks.append(.math(latex))
            } else if let hashes = trimmed.firstIndex(where: { $0 != "#" }), trimmed.hasPrefix("#"), trimmed[hashes] == " ", trimmed.distance(from: trimmed.startIndex, to: hashes) <= 6 {
                flush()
                blocks.append(.heading(trimmed.distance(from: trimmed.startIndex, to: hashes), String(trimmed[hashes...]).trimmingCharacters(in: .whitespaces)))
            } else if ["---", "***", "___"].contains(trimmed) {
                flush()
                blocks.append(.rule)
            } else if trimmed.hasPrefix(">") {
                flush()
                var quote = [String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)]
                while let next = lines.first, next.trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    lines = lines.dropFirst()
                    quote.append(String(next.trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                }
                blocks.append(.quote(quote.joined(separator: "\n")))
            } else if trimmed.hasPrefix("|"), let next = lines.first, next.contains("---") && next.contains("|") {
                flush()
                lines = lines.dropFirst()
                var rows = [cells(trimmed)]
                while let row = lines.first, row.trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    lines = lines.dropFirst()
                    rows.append(cells(row))
                }
                blocks.append(.table(rows))
            } else if let item = listItem(line) {
                flush()
                var items = [item.item]
                let ordered = item.ordered
                while let next = lines.first, let more = listItem(next) {
                    lines = lines.dropFirst()
                    items.append(more.item)
                }
                blocks.append(.list(items, ordered: ordered))
            } else if line.contains("!["), let pieces = splitImages(line) {
                for piece in pieces {
                    if case .paragraph(let text) = piece { paragraph.append(text) } else { flush(); blocks.append(piece) }
                }
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return blocks
    }

    /// `![alt](path)`, `![alt](<path with spaces>)`, either with an optional "title".
    private static let imagePattern = try! NSRegularExpression(pattern: #"!\[([^\]\n]*)\]\(\s*(?:<([^>\n]+)>|([^()\s]+))(?:\s+"[^"\n]*")?\s*\)"#)

    /// A paragraph line cut at the file images in it: `.paragraph` for the text around
    /// them, `.image` for each. Nil when it has none. An image at a web address is left
    /// as text, so nothing is fetched just because a reply names a URL; so is one inside
    /// a code span, where the syntax is being quoted rather than used.
    private static func splitImages(_ line: String) -> [MarkdownBlock]? {
        let source = line as NSString
        var pieces: [MarkdownBlock] = []
        var cursor = 0
        for match in imagePattern.matches(in: line, range: NSRange(location: 0, length: source.length)) {
            let bracketed = match.range(at: 2)
            let destination = source.substring(with: bracketed.location != NSNotFound ? bracketed : match.range(at: 3))
            let scheme = destination.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression).map { destination[$0].lowercased() }
            guard scheme == nil || scheme == "file:",
                  source.substring(to: match.range.location).filter({ $0 == "`" }).count.isMultiple(of: 2) else { continue }
            let before = source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)).trimmingCharacters(in: .whitespaces)
            if !before.isEmpty { pieces.append(.paragraph(before)) }
            pieces.append(.image(alt: source.substring(with: match.range(at: 1)), destination: destination))
            cursor = match.range.location + match.range.length
        }
        guard cursor > 0 else { return nil }
        let rest = source.substring(from: cursor).trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { pieces.append(.paragraph(rest)) }
        return pieces
    }

    private static func cells(_ row: String) -> [String] {
        var parts = row.trimmingCharacters(in: .whitespaces).split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.first == "" { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    private static func listItem(_ line: String) -> (item: Item, ordered: Bool)? {
        let indent = line.prefix(while: { $0 == " " }).count / 2
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var rest: Substring
        var ordered = false
        var number: Int?
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            rest = trimmed.dropFirst(2)
        } else if let dot = trimmed.firstIndex(of: "."), trimmed[..<dot].allSatisfy(\.isNumber), !trimmed[..<dot].isEmpty,
                  trimmed.index(after: dot) < trimmed.endIndex, trimmed[trimmed.index(after: dot)] == " " {
            rest = trimmed[trimmed.index(dot, offsetBy: 2)...]
            ordered = true
            number = Int(trimmed[..<dot])
        } else {
            return nil
        }
        var checked: Bool?
        if rest.hasPrefix("[ ] ") { checked = false; rest = rest.dropFirst(4) }
        else if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") { checked = true; rest = rest.dropFirst(4) }
        return (Item(text: String(rest), indent: indent, checked: checked, number: number), ordered)
    }
}
