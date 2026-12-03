import SwiftUI

struct ChatMoodSnapshot: Decodable, Equatable {
    struct Slot: Decodable, Equatable {
        let id: String
        let bot: String?
        let sessions: [String]?

        func matches(session: String, botID: String?) -> Bool {
            if let bot, !bot.isEmpty { return bot == botID }
            let expected = Self.sessionKey(session)
            return !expected.isEmpty && sessions?.contains(where: { Self.sessionKey($0) == expected }) == true
        }

        private static func sessionKey(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasPrefix("session-") ? String(trimmed.dropFirst("session-".count)) : trimmed
        }
    }

    struct Dimension: Decodable, Equatable, Identifiable {
        let key: String
        let label: String
        let value: Int
        var id: String { key }
    }

    struct Change: Decodable, Equatable {
        let at: Double
        let mood: Int
        let delta: Int?
        let reason: String?
        let dimsDelta: [String: Int]?

        var date: Date { Date(timeIntervalSince1970: at / 1_000) }
    }

    let ok: Bool
    let key: String
    let slots: [Slot]
    let mood: Int
    let moodLabel: String
    let emoji: String
    let dims: [Dimension]
    let lastReason: String?
    let timeline: [Change]?

    func belongs(to session: String, botID: String?) -> Bool {
        ok && slots.first(where: { $0.id == key })?.matches(session: session, botID: botID) == true
    }

    static func read(engine: EngineClient, sessionID: String, botID: String?, full: Bool = false) async throws -> ChatMoodSnapshot? {
        let endpoint = engine.origin.appendingPathComponent("dsh-feiyu-mood/state")
        func queryItems(key: String) -> [URLQueryItem] {
            var items = [URLQueryItem(name: "key", value: key)]
            if !full { items.insert(URLQueryItem(name: "summary", value: "1"), at: 0) }
            return items
        }
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = queryItems(key: sessionID)
        guard let url = components?.url else { return nil }
        var request = engine.request(url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await engine.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let state = try JSONDecoder().decode(ChatMoodSnapshot.self, from: data)
        if state.belongs(to: sessionID, botID: botID) { return state }

        // The endpoint can fall back to the most recent slot. Query the matching
        // slot by its exact key when it is present elsewhere in the list.
        guard state.ok, let slot = state.slots.first(where: { $0.matches(session: sessionID, botID: botID) }),
              slot.id != state.key else { return nil }
        components?.queryItems = queryItems(key: slot.id)
        guard let boundURL = components?.url else { return nil }
        request = engine.request(boundURL)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (boundData, boundResponse) = try await engine.session.data(for: request)
        guard (boundResponse as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let bound = try JSONDecoder().decode(ChatMoodSnapshot.self, from: boundData)
        return bound.belongs(to: sessionID, botID: botID) ? bound : nil
    }
}

/// 1:1 native SwiftUI reproduction of upstream `dsh-feiyu-mood/assets/widget.js`:
/// draggable full-body / 64px small-whale ornament + floating dark popover card (`#1b1c1f`)
/// with 5-tier `face-*.png` portraits, 7 colored dimension bars, inline 60%–160% scale slider,
/// top-right `–`/`▢` collapse button, and in-card full grouped timeline with deltas.
struct ChatMoodOrnament: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("dsh.chat.mood.ornamentScale") private var scale = 1.0
    @AppStorage("dsh.chat.mood.ornamentCompact") private var compact = false
    @AppStorage("dsh.chat.mood.ornamentX") private var positionX = 0.0
    @AppStorage("dsh.chat.mood.ornamentY") private var positionY = 0.0
    @GestureState private var drag: CGSize = .zero
    @State private var reading = Reading.loading
    @State private var fullSnapshot: ChatMoodSnapshot?
    @State private var panelOpen = false
    @State private var panelPage = PanelPage.main
    @State private var artwork: (name: String, image: UIImage)?
    @State private var faceArtwork: (name: String, image: UIImage)?

    private static var bundledCache: [String: UIImage] = [:]
    private static let defaultInset: CGFloat = 18

    private static func bundledURL(_ name: String) -> URL {
        EnginePaths.real("/opt/dsh/nodejs-project/chat-plugins/dsh-feiyu-mood/assets/\(name)")
    }

    private nonisolated static func decodeArtwork(_ raw: UIImage, maxSide: CGFloat) -> UIImage {
        let target: UIImage
        if max(raw.size.width * raw.scale, raw.size.height * raw.scale) > maxSide {
            target = raw.preparingThumbnail(of: CGSize(width: maxSide, height: maxSide)) ?? raw
        } else {
            target = raw
        }
        return target.preparingForDisplay() ?? target
    }

    let sessionID: String
    let botID: String?
    let available: CGSize

    private enum Reading: Equatable {
        case loading
        case unavailable
        case loaded(ChatMoodSnapshot?)
    }

    private enum PanelPage {
        case main
        case log
    }

    private var snapshot: ChatMoodSnapshot? {
        if case .loaded(let snap) = reading { return snap }
        return nil
    }

    private var effectiveScale: Double {
        min(1.6, max(0.6, scale))
    }

    private var artworkSize: CGFloat {
        let target = compact ? 64 : 180 * effectiveScale
        guard available.width > 36, available.height > 36 else { return target }
        return min(target, available.width - 36, available.height - 36)
    }

    private func clampedOffset(_ translation: CGSize) -> CGSize {
        let maxLeft = max(0, available.width - artworkSize - Self.defaultInset * 2)
        let maxUp = max(0, available.height - artworkSize - Self.defaultInset * 2)
        return CGSize(
            width: max(-maxLeft, min(0, positionX + translation.width)),
            height: max(-maxUp, min(0, positionY + translation.height))
        )
    }

    /// Top-left of the ornament in the `available` container coordinate space.
    private var ornamentOrigin: CGPoint {
        let off = clampedOffset(drag)
        let x = max(0, available.width - Self.defaultInset - artworkSize + off.width)
        let y = max(0, available.height - Self.defaultInset - artworkSize + off.height)
        return CGPoint(x: x, y: y)
    }

    private var panelWidth: CGFloat {
        guard available.width > 0 else { return 300 }
        return min(300, max(230, available.width - 16))
    }

    private var panelMaxHeight: CGFloat {
        guard available.height > 0 else { return 380 }
        return min(460, max(240, available.height * 0.62))
    }

    /// Matches `widget.js:positionPanel()`: centered horizontally over the ornament, clamped
    /// to 8pt screen margins, placed above when room fits else below.
    private var panelPosition: (left: CGFloat, top: CGFloat, placeAbove: Bool) {
        let w = panelWidth
        let estH = min(panelMaxHeight, panelPage == .log ? 380 : 340)
        let m: CGFloat = 8
        let orig = ornamentOrigin
        var left = orig.x + (artworkSize - w) / 2
        if left < m { left = m }
        if available.width > 0, left + w > available.width - m {
            left = max(m, available.width - m - w)
        }
        let placeAbove = orig.y >= estH + 20 || (available.height - (orig.y + artworkSize) < estH + 20 && orig.y > available.height / 2)
        let top: CGFloat
        if placeAbove {
            top = max(m, orig.y - estH - 10)
        } else {
            top = min(max(m, available.height - estH - m), orig.y + artworkSize + 10)
        }
        return (left, top, placeAbove)
    }

    private var spokenState: Text {
        switch reading {
        case .loaded(let snap?): Text(verbatim: "\(snap.moodLabel) \(snap.mood)/100")
        case .loaded(nil): Text("未绑定心情")
        case .unavailable: Text("加载失败")
        case .loading: Text("加载中")
        }
    }

    var body: some View {
        // Concrete ZStack anchor ensures `.task` always fires on frame 0 even while
        // `artwork` is still nil (a `Group` resolving to `EmptyView` drops `.task` in SwiftUI).
        ZStack(alignment: .bottomTrailing) {
            Color.clear
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)

            if panelOpen, available.width > 0, available.height > 0 {
                ZStack(alignment: .topLeading) {
                    Color.black.opacity(0.001)
                        .frame(width: available.width, height: available.height)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            panelOpen = false
                            panelPage = .main
                        }

                    ornamentButton
                        .position(x: ornamentOrigin.x + artworkSize / 2, y: ornamentOrigin.y + artworkSize / 2)

                    floatingPanel
                        .frame(width: panelWidth)
                        .frame(maxHeight: panelMaxHeight)
                        .offset(x: panelPosition.left, y: panelPosition.top)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
                .frame(width: available.width, height: available.height, alignment: .topLeading)
            } else {
                ornamentButton
                    .padding(.trailing, Self.defaultInset)
                    .padding(.bottom, Self.defaultInset)
                    .offset(clampedOffset(drag))
            }
        }
        .onChange(of: app.generation) {
            reading = .loading
            fullSnapshot = nil
            panelOpen = false
            panelPage = .main
            artwork = nil
            faceArtwork = nil
        }
        .task(id: "\(sessionID)/\(botID ?? "")/\(app.generation)/\(scenePhase)/\(panelOpen)") {
            guard scenePhase == .active else { return }
            let engine = app.client
            let moodNow = snapshot?.mood ?? 50
            if artwork == nil { await loadBodyArtwork(mood: moodNow, engine: engine) }
            if panelOpen && faceArtwork == nil { await loadFaceArtwork(mood: moodNow, engine: engine) }
            while !Task.isCancelled {
                if snapshot == nil, let botID, let bot = app.botTeam.bot(botID) {
                    await app.moodBindings.bindFirstBotIfNeeded(bot, engine: engine)
                }
                do {
                    let next = try await ChatMoodSnapshot.read(
                        engine: engine, sessionID: sessionID, botID: botID, full: panelOpen
                    )
                    guard !Task.isCancelled else { return }
                    if reading != .loaded(next) { reading = .loaded(next) }
                    if panelOpen { fullSnapshot = next }
                } catch {
                    guard !Task.isCancelled else { return }
                    if reading == .loading { reading = .unavailable }
                }
                let latestMood = snapshot?.mood ?? 50
                await loadBodyArtwork(mood: latestMood, engine: engine)
                if panelOpen { await loadFaceArtwork(mood: latestMood, engine: engine) }
                do { try await Task.sleep(for: .seconds(panelOpen ? 15 : 20)) } catch { return }
            }
        }
    }

    @ViewBuilder
    private var ornamentButton: some View {
        if let image = artwork?.image ?? Self.bundledCache["feiyu.png"] {
            Image(uiImage: image)
                .renderingMode(.original)
                .resizable()
                .scaledToFit()
                .frame(width: artworkSize, height: artworkSize)
                .shadow(color: compact ? .black.opacity(0.45) : .clear, radius: 6, x: 0, y: 4)
                .overlay(alignment: .bottomTrailing) {
                    if compact {
                        let text = snapshot.map { String($0.mood) } ?? "--"
                        Text(verbatim: text)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(MoodWebTheme.text)
                            .frame(width: 24, height: 24)
                            .background(MoodWebTheme.badgeBg, in: Circle())
                            .overlay(Circle().stroke(MoodWebTheme.badgeBorder, lineWidth: 1))
                            .offset(x: 4, y: 4)
                    }
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(Text("鱼的心情"))
                .accessibilityValue(spokenState)
                .onTapGesture {
                    panelOpen.toggle()
                    if panelOpen { panelPage = .main }
                }
                .highPriorityGesture(
                    DragGesture(minimumDistance: 6, coordinateSpace: .global)
                        .updating($drag) { value, state, _ in state = value.translation }
                        .onEnded { value in
                            let offset = clampedOffset(value.translation)
                            positionX = offset.width
                            positionY = offset.height
                        }
                )
        }
    }

    private var floatingPanel: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    switch reading {
                    case .loading:
                        ProgressView()
                            .tint(MoodWebTheme.text)
                            .frame(maxWidth: .infinity, minHeight: 80)
                    case .unavailable:
                        Text("心情状态加载失败")
                            .font(.system(size: 13))
                            .foregroundStyle(MoodWebTheme.muted)
                            .padding(.vertical, 16)
                    case .loaded(nil):
                        VStack(alignment: .leading, spacing: 8) {
                            Text("未绑定心情")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(MoodWebTheme.text)
                            Text("在「探索 → 插件 → 鱼的心情」中绑定当前 Bot 或会话。")
                                .font(.system(size: 13))
                                .foregroundStyle(MoodWebTheme.muted)
                        }
                        .padding(.trailing, 28)
                    case .loaded(let snap?):
                        if panelPage == .main {
                            panelMainPage(snap)
                        } else {
                            panelLogPage(fullSnapshot ?? snap)
                        }
                    }
                }
                .padding(14)
            }
            .fixedSize(horizontal: false, vertical: true)

            collapseModeButton
                .padding(.top, 8)
                .padding(.trailing, 8)
        }
        .background(MoodWebTheme.panelBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(MoodWebTheme.panelBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 15, x: 0, y: 8)
        .environment(\.colorScheme, .dark)
    }

    /// Exact `.fm-mini` button in top-right corner of the card:
    /// `–` shrinks to small whale and closes the panel; `▢` restores big whale and keeps the panel open.
    private var collapseModeButton: some View {
        Button {
            compact.toggle()
            let clamped = clampedOffset(.zero)
            positionX = clamped.width
            positionY = clamped.height
            if compact {
                panelOpen = false
                panelPage = .main
            }
        } label: {
            Text(verbatim: compact ? "▢" : "–")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(MoodWebTheme.muted)
                .frame(width: 22, height: 22)
                .background(MoodWebTheme.miniBg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(MoodWebTheme.miniBorder, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(compact ? "还原成大肥鱼" : "缩成小鲸鱼")
    }

    private func panelMainPage(_ snap: ChatMoodSnapshot) -> some View {
        let tier = MoodWebTheme.faceSpec(for: snap.mood)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                if let portrait = faceArtwork?.image ?? Self.bundledCache[tier.file] {
                    Image(uiImage: portrait)
                        .renderingMode(.original)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 64, height: 64)
                } else {
                    Text(verbatim: snap.emoji)
                        .font(.system(size: 38))
                        .frame(width: 64, height: 64)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "\(snap.mood)  \(tier.label)")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(MoodWebTheme.text)
                        .lineLimit(1)
                    Text(verbatim: (snap.lastReason?.isEmpty == false ? snap.lastReason! : "这会儿平静地待着，等你来。"))
                        .font(.system(size: 13))
                        .foregroundStyle(MoodWebTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.trailing, 24)
            }
            .padding(.bottom, 8)

            ForEach(snap.dims) { dim in
                HStack(spacing: 8) {
                    Text(verbatim: dim.label)
                        .font(.system(size: 13))
                        .foregroundStyle(MoodWebTheme.muted)
                        .frame(width: 34, alignment: .leading)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(MoodWebTheme.barTrack)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(MoodWebTheme.dimColor(dim.key))
                                .frame(width: geo.size.width * CGFloat(min(100, max(0, dim.value))) / 100.0)
                        }
                    }
                    .frame(height: 7)
                    Text(verbatim: "\(dim.value)")
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(MoodWebTheme.muted)
                        .frame(width: 28, alignment: .trailing)
                }
                .padding(.vertical, 3)
            }

            // Inline 60%–160% size slider identical to widget.js 0.8.0
            HStack(spacing: 8) {
                Text("大小")
                    .font(.system(size: 13))
                    .foregroundStyle(MoodWebTheme.muted)
                    .frame(width: 34, alignment: .leading)
                Slider(value: Binding(
                    get: { effectiveScale },
                    set: { next in
                        scale = next
                        let clamped = clampedOffset(.zero)
                        positionX = clamped.width
                        positionY = clamped.height
                    }
                ), in: 0.6...1.6, step: 0.05)
                .tint(MoodWebTheme.accent)
                Text(verbatim: "\(Int(round(effectiveScale * 100)))%")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(MoodWebTheme.muted)
                    .frame(width: 36, alignment: .trailing)
            }
            .padding(.top, 6)

            Button {
                panelPage = .log
                Task { await refreshFullLog() }
            } label: {
                Text("看完整记录 ▸")
                    .font(.system(size: 13))
                    .foregroundStyle(MoodWebTheme.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(MoodWebTheme.btnBorder, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
        }
    }

    private func panelLogPage(_ snap: ChatMoodSnapshot) -> some View {
        let entries = Array((snap.timeline ?? []).reversed())
        let grouped = groupTimeline(entries)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                panelPage = .main
            } label: {
                Text("‹ 返回当前心情")
                    .font(.system(size: 13))
                    .foregroundStyle(MoodWebTheme.accent)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 6)
            .padding(.trailing, 26)

            Text("心情完整记录")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MoodWebTheme.heading)
                .padding(.vertical, 6)

            if grouped.isEmpty {
                Text("还没有记录 —— 聊起来就有了。")
                    .font(.system(size: 13))
                    .foregroundStyle(MoodWebTheme.muted)
                    .padding(.vertical, 6)
            } else {
                ForEach(grouped, id: \.day) { section in
                    Text(verbatim: "\(section.day)　\(section.items.count) 条")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MoodWebTheme.heading)
                        .padding(.top, 10)
                        .padding(.bottom, 6)
                    ForEach(Array(section.items.enumerated()), id: \.offset) { _, change in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(verbatim: Self.timeOnly(change.date))
                                    .font(.system(size: 12).monospacedDigit())
                                    .foregroundStyle(MoodWebTheme.tlTime)
                                    .frame(width: 44, alignment: .leading)
                                Text(verbatim: "\(change.mood)")
                                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(MoodWebTheme.text)
                                    .frame(width: 28, alignment: .leading)
                                Text(verbatim: Self.deltaText(change.delta))
                                    .font(.system(size: 12).monospacedDigit())
                                    .foregroundStyle(MoodWebTheme.text)
                                    .frame(width: 40, alignment: .leading)
                                Text(verbatim: (change.reason?.isEmpty == false ? change.reason! : "—"))
                                    .font(.system(size: 13))
                                    .foregroundStyle(MoodWebTheme.text)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, 3)

                            let dimSummary = Self.dimsDeltaLine(change.dimsDelta)
                            if !dimSummary.isEmpty {
                                Text(verbatim: dimSummary)
                                    .font(.system(size: 11))
                                    .foregroundStyle(MoodWebTheme.tlDims)
                                    .padding(.leading, 50)
                                    .padding(.bottom, 4)
                            }
                            Divider().background(MoodWebTheme.rowDivider)
                        }
                    }
                }
            }
        }
    }

    private func refreshFullLog() async {
        guard let full = try? await ChatMoodSnapshot.read(
            engine: app.client, sessionID: sessionID, botID: botID, full: true
        ), !Task.isCancelled else { return }
        fullSnapshot = full
        reading = .loaded(full)
    }

    private func loadBodyArtwork(mood: Int, engine: EngineClient) async {
        let name = switch mood {
        case 80...: "feiyu-great.png"
        case 62...: "feiyu-good.png"
        case 42...: "feiyu.png"
        case 25...: "feiyu-worry.png"
        default: "feiyu-sad.png"
        }
        guard artwork?.name != name else { return }
        if let loaded = await loadImage(named: name, maxSide: 768, engine: engine) {
            artwork = (name, loaded)
        }
    }

    private func loadFaceArtwork(mood: Int, engine: EngineClient) async {
        let name = MoodWebTheme.faceSpec(for: mood).file
        guard faceArtwork?.name != name else { return }
        if let loaded = await loadImage(named: name, maxSide: 256, engine: engine) {
            faceArtwork = (name, loaded)
        }
    }

    private func loadImage(named name: String, maxSide: CGFloat, engine: EngineClient) async -> UIImage? {
        if let cached = Self.bundledCache[name] { return cached }
        let localPath = Self.bundledURL(name).path
        if FileManager.default.fileExists(atPath: localPath) {
            if let image = await Task.detached(priority: .utility, operation: {
                guard let raw = UIImage(contentsOfFile: localPath) else { return nil as UIImage? }
                return Self.decodeArtwork(raw, maxSide: maxSide)
            }).value {
                if !Task.isCancelled {
                    Self.bundledCache[name] = image
                    return image
                }
                return nil
            }
            guard !Task.isCancelled else { return nil }
        }
        let url = engine.origin.appendingPathComponent("dsh-feiyu-mood/\(name)")
        var request = engine.request(url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await engine.session.data(for: request),
              !Task.isCancelled, (response as? HTTPURLResponse)?.statusCode == 200,
              let image = await Task.detached(priority: .utility, operation: {
                  guard let raw = UIImage(data: data) else { return nil as UIImage? }
                  return Self.decodeArtwork(raw, maxSide: maxSide)
              }).value, !Task.isCancelled else { return nil }
        Self.bundledCache[name] = image
        return image
    }

    private struct DayGroup {
        let day: String
        var items: [ChatMoodSnapshot.Change]
    }

    private func groupTimeline(_ entries: [ChatMoodSnapshot.Change]) -> [DayGroup] {
        var groups: [DayGroup] = []
        for entry in entries {
            let day = Self.dayString(entry.date)
            if groups.last?.day == day {
                groups[groups.count - 1].items.append(entry)
            } else {
                groups.append(DayGroup(day: day, items: [entry]))
            }
        }
        return groups
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func dayString(_ date: Date) -> String { dayFormatter.string(from: date) }
    private static func timeOnly(_ date: Date) -> String { timeFormatter.string(from: date) }

    private static func deltaText(_ dt: Int?) -> String {
        let n = dt ?? 0
        if n > 0 { return "▲+\(n)" }
        if n < 0 { return "▼\(n)" }
        return "·"
    }

    private static func dimsDeltaLine(_ dimsDelta: [String: Int]?) -> String {
        guard let dimsDelta else { return "" }
        let parts = MoodWebTheme.dimOrder.compactMap { key, label -> String? in
            guard let v = dimsDelta[key], v != 0 else { return nil }
            return "\(label)\(v > 0 ? "+" : "")\(v)"
        }
        return parts.joined(separator: "　")
    }
}

private enum MoodWebTheme {
    static let panelBg = Color(red: 0x1b / 255, green: 0x1c / 255, blue: 0x1f / 255)
    static let panelBorder = Color(white: 0.5).opacity(0.28)
    static let text = Color(red: 0xe8 / 255, green: 0xe8 / 255, blue: 0xea / 255)
    static let muted = Color(red: 0x9a / 255, green: 0xa0 / 255, blue: 0xa6 / 255)
    static let heading = Color(red: 0xc9 / 255, green: 0xcd / 255, blue: 0xd3 / 255)
    static let accent = Color(red: 0x8f / 255, green: 0xa8 / 255, blue: 0xc8 / 255)
    static let tlTime = Color(red: 0x7a / 255, green: 0x80 / 255, blue: 0x88 / 255)
    static let tlDims = Color(red: 0x8a / 255, green: 0x93 / 255, blue: 0xa0 / 255)
    static let barTrack = Color(white: 0.5).opacity(0.2)
    static let btnBorder = Color(white: 0.5).opacity(0.35)
    static let rowDivider = Color(white: 0.5).opacity(0.1)
    static let badgeBg = Color(red: 0x1b / 255, green: 0x1c / 255, blue: 0x1f / 255).opacity(0.94)
    static let badgeBorder = Color(white: 0.5).opacity(0.4)
    static let miniBg = Color(white: 0.5).opacity(0.14)
    static let miniBorder = Color(white: 0.5).opacity(0.25)

    static let dimOrder: [(String, String)] = [
        ("happy", "开心"), ("calm", "踏实"), ("sweet", "甜蜜"),
        ("heartache", "心疼"), ("worry", "担心"), ("sad", "难过"), ("jealous", "吃醋"),
    ]

    static func dimColor(_ key: String) -> Color {
        switch key {
        case "happy": Color(red: 0x5d / 255, green: 0xdc / 255, blue: 0x8a / 255)
        case "calm": Color(red: 0x7a / 255, green: 0xaa / 255, blue: 0xdc / 255)
        case "sweet": Color(red: 0xe2 / 255, green: 0x8f / 255, blue: 0xc0 / 255)
        case "heartache": Color(red: 0xe0 / 255, green: 0xb0 / 255, blue: 0x70 / 255)
        case "worry": Color(red: 0xe8 / 255, green: 0xa2 / 255, blue: 0x5b / 255)
        case "sad": Color(red: 0x7a / 255, green: 0x96 / 255, blue: 0xc8 / 255)
        case "jealous": Color(red: 0xc8 / 255, green: 0x8f / 255, blue: 0xdc / 255)
        default: Color(white: 0.54)
        }
    }

    static func faceSpec(for mood: Int) -> (file: String, label: String) {
        switch mood {
        case 80...: ("face-great.png", "欢喜")
        case 62...: ("face-good.png", "开心")
        case 42...: ("face-ok.png", "一般")
        case 25...: ("face-worry.png", "心疼")
        default: ("face-sad.png", "难过")
        }
    }
}
