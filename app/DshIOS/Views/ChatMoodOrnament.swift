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

        func dimensionChanges(labels: [String: String]) -> [(label: String, delta: Int)] {
            let names = ["happy": "开心", "calm": "踏实", "sweet": "甜蜜", "heartache": "心疼",
                         "worry": "担心", "sad": "难过", "jealous": "吃醋", "angry": "生气"]
            return (dimsDelta ?? [:]).sorted { $0.key < $1.key }.compactMap { key, amount in
                guard amount != 0 else { return nil }
                return (labels[key] ?? names[key] ?? key, amount)
            }
        }

        static func signed(_ amount: Int) -> String {
            amount > 0 ? "+\(amount)" : String(amount)
        }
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

/// The ornament presents the plugin's state and opens the native mood sheet.
struct ChatMoodOrnament: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("dsh.chat.mood.ornamentScale") private var scale = 1.0
    @AppStorage("dsh.chat.mood.ornamentCompact") private var compact = false
    @AppStorage("dsh.chat.mood.ornamentX") private var positionX = 0.0
    @AppStorage("dsh.chat.mood.ornamentY") private var positionY = 0.0
    @GestureState private var drag: CGSize = .zero
    @State private var reading = Reading.loading
    @State private var showingDetails = false
    @State private var historyLoadFailed = false
    @State private var artwork: (name: String, image: UIImage)?
    @State private var faceArtwork: (name: String, image: UIImage)?

    private static var bundledCache: [String: UIImage] = [:]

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

    private var snapshot: ChatMoodSnapshot? {
        if case .loaded(let snap) = reading { return snap }
        return nil
    }

    private var artworkSize: CGFloat {
        let target = compact ? 64 : 180 * min(1.6, max(0.4, scale))
        guard available.width > 32, available.height > 24 else { return target }
        return min(target, available.width - 32, available.height - 24)
    }

    private func dragOffset(_ translation: CGSize) -> CGSize {
        CGSize(
            width: max(-max(0, available.width - artworkSize - 32), min(0, positionX + translation.width)),
            height: max(-max(0, available.height - artworkSize - 24), min(0, positionY + translation.height))
        )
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
        ZStack {
            Color.clear.frame(width: 1, height: 1).allowsHitTesting(false)
            if let image = artwork?.image ?? Self.bundledCache["feiyu.png"] {
                Image(uiImage: image)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(width: artworkSize, height: artworkSize)
                    .overlay(alignment: .bottomTrailing) {
                        if compact, let snapshot {
                            Text(snapshot.mood, format: .number)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 24, height: 24)
                                .background(Color(white: 0.11).opacity(0.94), in: Circle())
                        }
                    }
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(Text("鱼的心情"))
                    .accessibilityValue(spokenState)
                    .onTapGesture(perform: showDetails)
                    .accessibilityAction { showDetails() }
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 6, coordinateSpace: .global)
                            .updating($drag) { value, state, _ in state = value.translation }
                            .onEnded { value in
                                let offset = dragOffset(value.translation)
                                positionX = offset.width
                                positionY = offset.height
                            }
                    )
                    .offset(dragOffset(drag))
            }
        }
        .sheet(isPresented: $showingDetails) {
            NavigationStack {
                Group {
                    switch reading {
                    case .loading:
                        ProgressView("加载中")
                    case .unavailable:
                        ContentUnavailableView("加载失败", systemImage: "wifi.exclamationmark")
                    case .loaded(nil):
                        ContentUnavailableView {
                            Label("未绑定心情", systemImage: "link")
                        } description: {
                            Text("在「探索 → 插件 → 插件设置 → 鱼的心情」中绑定当前 Bot 或会话。")
                        } actions: {
                            NavigationLink("鱼的心情") { ChatMoodSettings().navigationTitle("鱼的心情") }
                        }
                    case .loaded(let snapshot?):
                        moodDetails(snapshot)
                    }
                }
                .navigationTitle("鱼的心情")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: app.generation) {
            reading = .loading
            showingDetails = false
            artwork = nil
            faceArtwork = nil
        }
        .task(id: "\(sessionID)/\(botID ?? "")/\(app.generation)/\(scenePhase)/\(showingDetails)") {
            guard scenePhase == .active else { return }
            let engine = app.client
            let moodNow = snapshot?.mood ?? 50
            if artwork == nil { await loadBodyArtwork(mood: moodNow, engine: engine) }
            while !Task.isCancelled {
                if snapshot == nil, let botID, let bot = app.botTeam.bot(botID) {
                    await app.moodBindings.bindFirstBotIfNeeded(bot, engine: engine)
                }
                do {
                    let next = try await ChatMoodSnapshot.read(
                        engine: engine, sessionID: sessionID, botID: botID, full: showingDetails
                    )
                    guard !Task.isCancelled else { return }
                    if reading != .loaded(next) { reading = .loaded(next) }
                    if showingDetails { historyLoadFailed = false }
                } catch {
                    guard !Task.isCancelled else { return }
                    if reading == .loading { reading = .unavailable }
                    if showingDetails { historyLoadFailed = true }
                }
                let latestMood = snapshot?.mood ?? 50
                await loadBodyArtwork(mood: latestMood, engine: engine)
                if showingDetails { await loadFaceArtwork(mood: latestMood, engine: engine) }
                do { try await Task.sleep(for: .seconds(showingDetails ? 15 : 20)) } catch { return }
            }
        }
    }

    private func showDetails() {
        historyLoadFailed = false
        showingDetails = true
    }

    private func moodDetails(_ snapshot: ChatMoodSnapshot) -> some View {
        List {
            Section {
                LabeledContent {
                    Text(verbatim: "\(snapshot.mood)/100").monospacedDigit()
                } label: {
                    HStack {
                        if let portrait = faceArtwork?.image {
                            Image(uiImage: portrait).resizable().scaledToFit().frame(width: 44, height: 44)
                        }
                        Text(verbatim: "\(snapshot.emoji) \(snapshot.moodLabel)")
                    }
                }
                if let reason = snapshot.lastReason, !reason.isEmpty {
                    Text(verbatim: reason).foregroundStyle(.secondary)
                }
            }
            ornamentSizeSection
            if !snapshot.dims.isEmpty {
                Section("情绪") {
                    ForEach(snapshot.dims) { dimension in
                        LabeledContent {
                            Text(dimension.value, format: .number).monospacedDigit()
                        } label: {
                            Text(verbatim: dimension.label)
                        }
                    }
                }
            }
            Section("完整时间线") {
                if let timeline = snapshot.timeline, !timeline.isEmpty {
                    let labels = snapshot.dims.reduce(into: [String: String]()) { $0[$1.key] = $1.label }
                    ForEach(Array(timeline.reversed().enumerated()), id: \.offset) { entry in
                        ChatMoodHistoryRow(change: entry.element, labels: labels)
                    }
                } else if historyLoadFailed {
                    Text("加载失败").foregroundStyle(.secondary)
                } else if snapshot.timeline == nil {
                    ProgressView("加载中")
                } else {
                    Text("还没有心情记录")
                }
            }
        }
        .groupedList()
    }

    private var ornamentSizeSection: some View {
        Section("挂饰") {
            LabeledContent("挂饰大小", value: scale.formatted(.percent))
            Slider(value: $scale, in: 0.4...1.6, step: 0.05)
                .accessibilityLabel("挂饰大小")
            if compact {
                Text("当前已开启「使用小挂饰」，在插件设置里关闭后大小滑块才会生效。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button("恢复默认大小") {
                scale = 1.0
            }
        }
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
        let name = switch mood {
        case 80...: "face-great.png"
        case 62...: "face-good.png"
        case 42...: "face-ok.png"
        case 25...: "face-worry.png"
        default: "face-sad.png"
        }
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
}

struct ChatMoodHistoryRow: View {
    let change: ChatMoodSnapshot.Change
    var labels: [String: String] = [:]

    var body: some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 4) {
                Text(verbatim: "\(change.mood)/100").monospacedDigit()
                    .foregroundStyle(.primary)
                if let delta = change.delta {
                    Text(verbatim: ChatMoodSnapshot.Change.signed(delta))
                        .font(.footnote.monospacedDigit())
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                if change.at > 0 { Text(change.date, format: .dateTime.month().day().hour().minute()) }
                if let reason = change.reason, !reason.isEmpty {
                    Text(verbatim: reason).font(.footnote).foregroundStyle(.secondary)
                }
                let changes = change.dimensionChanges(labels: labels)
                if !changes.isEmpty {
                    Text(verbatim: changes.map { "\($0.label) \(ChatMoodSnapshot.Change.signed($0.delta))" }.joined(separator: " · "))
                        .font(.footnote)
                }
            }
        }
    }
}
