import SwiftUI
import UniformTypeIdentifiers

/// 「分享为图片」: the conversation drawn as one long picture, sent on through the system share
/// sheet or saved to the album. Nothing leaves the phone but the picture: no link, no upload.
/// The reader picks the rounds it holds; the picture has the questions and the replies, the work
/// in between as one line per reply, secrets drawn as dots, and the AI label at its foot.
struct ConversationShareSheet: View {
    let snapshot: ShareFocus
    @Environment(AppModel.self) private var app
    @Environment(\.locale) private var locale
    @State private var selection: ShareSelection
    @State private var showAll = false
    @State private var rendered: (revision: UUID, image: UIImage)?
    @State private var drawing = false
    @State private var saving = false

    init(snapshot: ShareFocus) {
        self.snapshot = snapshot
        _selection = State(initialValue: ShareSelection(ids: snapshot.initial))
    }

    private var image: UIImage? { rendered?.revision == selection.revision ? rendered?.image : nil }
    private var title: String { snapshot.title(for: selection.ids) }
    private var chosen: [ShareRound] { snapshot.rounds.filter { selection.ids.contains($0.id) } }

    var body: some View {
        let revision = selection.revision
        let rounds = snapshot.rounds
        let picker = showAll || !snapshot.isReply
        let visible = snapshot.visible(showAll: showAll)
        let binding = Binding(get: { selection.ids }, set: { selection.replace(with: $0) })
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
            ScrollView {
                if rounds.isEmpty {
                    Text("这个会话还没有可以分享的内容")
                        .font(.callout)
                        .foregroundStyle(Palette.secondary)
                        .padding(.top, 80)
                } else if visible.isEmpty {
                    Button("查看全部") { showAll = true }.padding(.top, 80)
                } else {
                    ConversationShareCard(title: title, rounds: visible, selection: binding)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Palette.stroke) }
                        .frame(maxWidth: ConversationShareCard.width + 44)
                        .padding(16)
                        .frame(maxWidth: .infinity)
                }
            }
            .onChange(of: showAll) { _, _ in
                if let focus = snapshot.initial.first { proxy.scrollTo(focus, anchor: .top) }
            }
            }
            if !visible.isEmpty {
                actions
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 16)
            }
        }
        .background(Palette.grouped)
        .navigationTitle("分享为图片")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if rounds.count > 1 && !visible.isEmpty {
                ToolbarItem(placement: .topBarLeading) {
                    if picker {
                        let all = selection.ids.count == rounds.count
                        Button(all ? LocalizedStringKey("全不选") : "全选") {
                            selection.replace(with: all ? [] : Set(rounds.map(\.id)))
                        }
                    } else {
                        Button("查看全部") { showAll = true }
                    }
                }
            }
        }
        // Drawn again a moment after the choice settles, so tapping through rounds stays quick.
        .task(id: revision) {
            guard revision == selection.revision else { return }
            rendered = nil
            guard !selection.ids.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, revision == selection.revision else { return }
            drawing = true
            defer { drawing = false }
            if let picture = ConversationShareCard.draw(title: title, rounds: chosen, locale: locale),
               !Task.isCancelled, revision == selection.revision {
                rendered = (revision, picture)
            }
        }
    }

    private var actions: some View {
        let revision = selection.revision
        return VStack(spacing: 8) {
            Text(selection.ids.isEmpty ? String(localized: "点左边的圆圈选择要分享的对话") : String(localized: "已选 \(selection.ids.count) 轮对话"))
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
            HStack(spacing: 10) {
                Button {
                    guard revision == selection.revision, let image else { return }
                    saving = true
                    Task {
                        defer { saving = false }
                        await PhotoAlbum.add(image, app: app)
                    }
                } label: { Label("保存到相册", systemImage: "square.and.arrow.down") }
                    .buttonStyle(.capsule(.secondary))
                    .disabled(image == nil || saving)
                if image != nil {
                    ShareButton({
                        guard revision == selection.revision, let image else { return [] }
                        return SharedPicture(name: title, image: image).shareItems
                    }) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.capsule())
                } else {
                    Button {} label: {
                        if drawing { ProgressView() } else { Label("分享", systemImage: "square.and.arrow.up") }
                    }
                    .buttonStyle(.capsule())
                    .disabled(true)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
    }
}

/// A picture handed to the share sheet as a PNG file named after the conversation, so it keeps
/// that name in Files, AirDrop and chat apps.
struct SharedPicture {
    let name: String
    let image: UIImage

    /// The PNG file, written to the temporary folder when shared; the bare image if it cannot be written.
    var shareItems: [Any] {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        // A second share with the same title must not overwrite a receiver's still-pending file.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(safe.isEmpty ? "Firefly" : String(safe.prefix(60))).appendingPathExtension("png")
        guard let data = image.pngData(),
              (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)) != nil,
              (try? data.write(to: url, options: .atomic)) != nil else { return [image] }
        return [url]
    }
}

// MARK: - What the picture holds

/// One round of the conversation: a message of the user's (or what started the turn) and the replies to it.
struct ShareRound: Identifiable, Hashable {
    enum Entry: Hashable {
        case user(text: String, images: Int, files: [String])
        /// Something other than the user started the work (a reminder, an event).
        case trigger(title: String, symbol: String)
        /// A reply: its closing words, and its work as the timeline's one line (「运行了 3 条命令」).
        case reply(text: String, work: String?)
    }

    let id: String
    var entries: [Entry]
    /// Earlier fragments of a steered turn are not the completed reply the menu belongs to.
    private var completedTurn: Int?

    static func initialSelection(in rounds: [ShareRound], turn: Int?) -> Set<String> {
        guard let turn else { return Set(rounds.map(\.id)) }
        let matches = rounds.filter { $0.completedTurn == turn }
        guard matches.count == 1, let id = matches.first?.id,
              rounds.filter({ $0.id == id }).count == 1 else { return [] }
        return [id]
    }

    /// The rounds of a loaded timeline. A reply still being written is left out.
    static func rounds(items: [TimelineItem], running: Bool) -> [ShareRound] {
        var rounds: [ShareRound] = []
        var replyTurn: Int?
        var separated = false
        for item in items {
            switch item {
            case .user(_, let text, let attachments, _):
                replyTurn = nil
                separated = false
                let plain = SessionMention.plain(text)
                rounds.append(ShareRound(id: item.id, entries: [.user(
                    text: SecretMask.masked(plain) ?? plain,
                    images: attachments.filter(\.isImage).count,
                    files: attachments.filter { !$0.isImage }.map { $0.name ?? String(localized: "附件") }
                )]))
            case .questionReply(let reply):
                replyTurn = nil
                separated = false
                rounds.append(ShareRound(id: item.id, entries: [
                    .user(text: SecretMask.masked(reply.copyText) ?? reply.copyText, images: 0, files: [])
                ]))
            case .moderated:
                separated = true
            case .trigger(let trigger):
                replyTurn = nil
                separated = trigger.post
                if separated { continue }
                rounds.append(ShareRound(id: item.id, entries: [.trigger(title: trigger.title, symbol: trigger.symbol)]))
            case .assistant(let turn, let blocks, _, let ended):
                // A later turn without a visible prompt cannot borrow the previous question.
                if let replyTurn, replyTurn != turn { separated = true }
                replyTurn = turn
                if ended == nil && running { continue }
                let text = closingText(blocks)
                let calls = blocks.compactMap { if case .tool(let call) = $0 { call } else { nil } }
                guard !text.isEmpty || !calls.isEmpty else { continue }
                if rounds.isEmpty || separated {
                    rounds.append(ShareRound(id: item.id, entries: []))
                    separated = false
                }
                rounds[rounds.count - 1].entries.append(.reply(
                    text: SecretMask.masked(text) ?? text, work: calls.isEmpty ? nil : StepKind.title(calls: calls)
                ))
                if ended != nil {
                    rounds[rounds.count - 1].completedTurn = turn
                    separated = true
                }
            default: break
            }
        }
        // A round needs something to show besides what started it.
        return rounds.filter { round in
            round.entries.contains { if case .trigger = $0 { false } else { true } }
        }
    }

    /// The words the reply ends on, as the timeline shows them under the work; a reply that ends
    /// on a tool call (stopped, failed) keeps whatever it said.
    private static func closingText(_ blocks: [AssistantBlock]) -> String {
        var tail: [String] = []
        for block in blocks.reversed() {
            guard case .text(_, let text) = block else { break }
            tail.insert(text, at: 0)
        }
        let closing = tail.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !closing.isEmpty { return closing }
        return blocks.compactMap { if case .text(_, let text) = $0 { text } else { nil } }
            .joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Capture content at the tap. A missing/replaced reply is not a request to share the conversation.
struct ShareFocus: Identifiable {
    enum Origin { case conversation, reply(TimelineItem?) }
    let id = UUID()
    let rounds: [ShareRound]
    let initial: Set<String>
    let isReply: Bool
    private let conversationTitle: String

    init(title: String, items: [TimelineItem], running: Bool, origin: Origin) {
        conversationTitle = title
        rounds = ShareRound.rounds(items: items, running: running)
        switch origin {
        case .conversation:
            isReply = false
            initial = ShareRound.initialSelection(in: rounds, turn: nil)
        case .reply(let source):
            isReply = true
            guard let source, case .assistant(let turn, _, _, .some) = source,
                  items.filter({ if case .assistant(turn, _, _, .some) = $0 { true } else { false } }) == [source] else {
                initial = []
                return
            }
            initial = ShareRound.initialSelection(in: rounds, turn: turn)
        }
    }

    func visible(showAll: Bool) -> [ShareRound] {
        showAll || !isReply ? rounds : rounds.filter { initial.contains($0.id) }
    }

    /// Auto-titles may quote an unselected question. This is also the exported filename.
    func title(for selected: Set<String>) -> String {
        !isReply && selected == initial ? conversationTitle : String(localized: "分享为图片")
    }
}

/// Re-selecting A after A → B must never revive the first rendering of A.
struct ShareSelection {
    private(set) var ids: Set<String>
    private(set) var revision = UUID()

    mutating func replace(with next: Set<String>) {
        guard ids != next else { return }
        ids = next
        revision = UUID()
    }
}

// MARK: - The picture

/// The conversation as it is drawn into the picture, at a fixed width so every phone makes the
/// same one, in light colours whatever the app's appearance: it is read on someone else's screen.
/// With a selection it is the sheet's preview: a circle beside each round picks it.
struct ConversationShareCard: View {
    let title: String
    let rounds: [ShareRound]
    var selection: Binding<Set<String>>?

    static let width: CGFloat = 390
    /// The most pixels a picture may have; a longer one is drawn at a lower scale (never below 1).
    private static let pixelBudget: CGFloat = 32_000_000

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 16)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rounds) { round in
                    row(round).id(round.id)
                }
            }
            .padding(.vertical, 8)
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
        }
        .background(Palette.background)
        // The preview shows what the picture will: code whole, tables wrapped, no buttons.
        .environment(\.drawnAsPicture, true)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Group {
                    if let image = AppStoreApp.iconImage {
                        Image(uiImage: image).resizable()
                    } else {
                        Image("LaunchMark").resizable().scaledToFit()
                    }
                }
                .frame(width: 22, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text(verbatim: "Firefly").font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
                Text(Date.now, format: .dateTime.year().month().day())
                    .font(.caption)
                    .foregroundStyle(Palette.secondary)
            }
            Text(title)
                .font(.title3.weight(.bold))
                .foregroundStyle(Palette.ink)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles").font(.caption2)
            Text("内容由 AI 生成")
            Spacer(minLength: 8)
            Text(verbatim: AppLinks.site.host() ?? "")
        }
        .font(.caption)
        .foregroundStyle(Palette.secondary)
        .lineLimit(1)
    }

    @ViewBuilder
    private func row(_ round: ShareRound) -> some View {
        let content = VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(round.entries.enumerated()), id: \.offset) { _, entry in
                self.entry(entry)
            }
        }
        .padding(.vertical, 12)
        if let selection {
            let on = selection.wrappedValue.contains(round.id)
            HStack(alignment: .top, spacing: 0) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(on ? Color.accentColor : Palette.faint)
                    .frame(width: 44, height: 44)
                    .padding(.top, 4)
                content
                    .padding(.trailing, 20)
                    .opacity(on ? 1 : 0.35)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if on { selection.wrappedValue.remove(round.id) } else { selection.wrappedValue.insert(round.id) }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        } else {
            content.padding(.horizontal, 20)
        }
    }

    @ViewBuilder
    private func entry(_ entry: ShareRound.Entry) -> some View {
        switch entry {
        case .user(let text, let images, let files):
            VStack(alignment: .trailing, spacing: 6) {
                if images > 0 {
                    attachmentChip(images == 1 ? String(localized: "1 张图片") : String(localized: "\(images) 张图片"), symbol: "photo")
                }
                ForEach(Array(files.enumerated()), id: \.offset) { _, name in
                    attachmentChip(name, symbol: "doc")
                }
                if !text.isEmpty {
                    Text(text)
                        .font(.body)
                        .lineSpacing(3)
                        .foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(Palette.bubble, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 48)
        case .trigger(let title, let symbol):
            Label(title, systemImage: symbol)
                .font(.subheadline)
                .foregroundStyle(Palette.secondary)
        case .reply(let text, let work):
            VStack(alignment: .leading, spacing: 8) {
                if let work {
                    Label(work, systemImage: "checklist")
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondary)
                        .lineLimit(1)
                }
                if !text.isEmpty {
                    MarkdownView(text: text, cached: false, selectable: false, intelligentSummaries: true)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func attachmentChip(_ name: String, symbol: String) -> some View {
        Label(name, systemImage: symbol)
            .font(.footnote)
            .foregroundStyle(Palette.secondary)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Palette.field, in: Capsule())
    }

    /// The picture: 3× for a usual conversation, lower for a very long one so it stays a size a
    /// phone can hold and a chat app will take.
    @MainActor
    static func draw(title: String, rounds: [ShareRound], locale: Locale) -> UIImage? {
        let card = ConversationShareCard(title: title, rounds: rounds)
            .frame(width: width)
            .environment(\.colorScheme, .light)
            .environment(\.dynamicTypeSize, .large)
            .environment(\.locale, locale)
        if dropsPicturesInText {
            return drawnInSlices(card)
        }
        let renderer = ImageRenderer(content: card)
        var picture: UIImage?
        renderer.render { size, draw in
            picture = paper(size) { context, _ in
                // SwiftUI draws as Core Graphics does, from the bottom up.
                context.translateBy(x: 0, y: size.height)
                context.scaleBy(x: 1, y: -1)
                draw(context)
            }
        }
        return picture
    }

    /// A picture `size` points big, a whole number of pixels each way and filled with the card's
    /// background first: a card that ends part-way through a pixel would otherwise leave that last
    /// row black. `body` gets the scale it is drawn at.
    @MainActor
    private static func paper(_ size: CGSize, _ body: (CGContext, CGFloat) -> Void) -> UIImage? {
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = max(1, min(3, (pixelBudget / (size.width * size.height)).squareRoot()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        // The default `.automatic` context crashes on iOS 17 as soon as SwiftUI opens a
        // transparency layer in it (`rip_auto_context_begin_layer`), and dims what is drawn into
        // it on iOS 18.
        if #unavailable(iOS 26) {
            format.preferredRange = .standard
        }
        let whole = CGSize(width: (size.width * scale).rounded(.up) / scale,
                           height: (size.height * scale).rounded(.up) / scale)
        let background = UIColor(named: "Background")?.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)) ?? .white
        return UIGraphicsImageRenderer(size: whole, format: format).image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: whole))
            body(context.cgContext, scale)
        }
    }

    /// iOS 18 leaves the pictures inside running text (inline formulas, link icons) out of what
    /// `ImageRenderer.render` draws into Core Graphics, a blank page in place of each.
    private static var dropsPicturesInText: Bool {
        if #available(iOS 26, *) { return false }
        if #available(iOS 18, *) { return true }
        return false
    }

    /// The card through `ImageRenderer`'s own rasteriser, which does draw those pictures. What it
    /// makes cannot be taller than a GPU texture (one 8,511 pixels tall came back with nothing to
    /// read), so the card goes through it a slice at a time.
    @MainActor
    private static func drawnInSlices(_ card: some View) -> UIImage? {
        let card = card.fixedSize(horizontal: false, vertical: true)
        // The size `render` reports counts those blank pages, which stand taller than what they
        // replace, so the card measures itself in the rasteriser instead.
        let measured = Measured()
        let probe = ImageRenderer(content: card
            .background(GeometryReader { measured.take($0.size) })
            .frame(width: width, height: 1, alignment: .top)
            .clipped())
        probe.scale = 3
        _ = probe.uiImage
        let size = CGSize(width: width, height: measured.size.height)
        var whole = true
        let picture = paper(size) { _, scale in
            let slice = (4096 / scale).rounded(.down)
            var top: CGFloat = 0
            while top < size.height {
                let height = min(slice, size.height - top)
                let piece = ImageRenderer(content: card
                    .offset(y: -top)
                    .frame(width: size.width, height: height, alignment: .top)
                    .clipped())
                piece.scale = scale
                piece.isOpaque = true
                guard let image = piece.uiImage else {
                    whole = false
                    return
                }
                image.draw(in: CGRect(x: 0, y: top, width: size.width, height: height))
                top += height
            }
        }
        return whole ? picture : nil
    }

    /// The size a view was laid out at, noted while it is drawn.
    @MainActor
    private final class Measured {
        var size = CGSize.zero

        func take(_ size: CGSize) -> Color {
            self.size = size
            return .clear
        }
    }
}
