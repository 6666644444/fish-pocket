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
        let reason: String?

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

    static func read(engine: EngineClient, sessionID: String, botID: String?) async throws -> ChatMoodSnapshot? {
        let endpoint = engine.origin.appendingPathComponent("dsh-feiyu-mood/state")
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "summary", value: "1"), URLQueryItem(name: "key", value: sessionID),
        ]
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
        components?.queryItems = [
            URLQueryItem(name: "summary", value: "1"), URLQueryItem(name: "key", value: slot.id),
        ]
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

/// The ornament presents the plugin's state. It never asks a model to judge a turn.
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
    @State private var artwork: (name: String, image: UIImage)?
    private static var bundledCache: [String: UIImage] = [:]
    private static func bundledURL(_ name: String) -> URL {
        EnginePaths.real("/opt/dsh/nodejs-project/chat-plugins/dsh-feiyu-mood/assets/\(name)")
    }
    /// Downsample oversized 1254×1254 mood PNGs to crisp 3× display resolution off the main thread,
    /// cutting GPU texture bandwidth & decode cost while remaining visually identical up to max scale.
    private nonisolated static func decodeArtwork(_ raw: UIImage) -> UIImage {
        let maxSide: CGFloat = 768
        let target: UIImage
        if max(raw.size.width * raw.scale, raw.size.height * raw.scale) > maxSide {
            target = raw.preparingThumbnail(of: CGSize(width: maxSide, height: maxSide)) ?? raw
        } else {
            target = raw
        }
        return target.preparingForDisplay() ?? target
    }
    private var usesBundledPlugin: Bool {
        app.plugins.package(ChatPlugin.mood.rawValue)?.source?.hasSuffix("/.firefly-chat/node_modules/dsh-feiyu-mood") == true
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
        if case .loaded(let snapshot) = reading { return snapshot }
        return nil
    }

    private var artworkSize: CGFloat {
        let target = compact ? 64 : 180 * scale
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
        case .loaded(let snapshot?):
            Text(verbatim: "\(snapshot.moodLabel) \(snapshot.mood)/100")
        case .loaded(nil):
            Text("未绑定心情")
        case .unavailable:
            Text("加载失败")
        case .loading:
            Text("加载中")
        }
    }

    var body: some View {
        ZStack {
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
                    .onTapGesture {
                        showingDetails = true
                    }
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
        }
        .task(id: "\(sessionID)/\(botID ?? "")/\(app.generation)/\(scenePhase)/\(showingDetails)") {
            guard scenePhase == .active else { return }
            let engine = app.client
            if artwork == nil {
                await loadArtwork(mood: snapshot?.mood ?? 50, engine: engine)
            }
            while !Task.isCancelled {
                if snapshot == nil, usesBundledPlugin, let botID, let bot = app.botTeam.bot(botID) {
                    await app.moodBindings.bindFirstBotIfNeeded(bot, engine: engine)
                }
                do {
                    let next = try await ChatMoodSnapshot.read(engine: engine, sessionID: sessionID, botID: botID)
                    guard !Task.isCancelled else { return }
                    if reading != .loaded(next) { reading = .loaded(next) }
                } catch {
                    guard !Task.isCancelled else { return }
                    if reading == .loading { reading = .unavailable }
                }
                await loadArtwork(mood: snapshot?.mood ?? 50, engine: engine)
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    private func loadArtwork(mood: Int, engine: EngineClient) async {
        // Use the installed plugin's original PNGs and the thresholds in its widget.js.
        let name = switch mood {
        case 80...: "feiyu-great.png"
        case 62...: "feiyu-good.png"
        case 42...: "feiyu.png"
        case 25...: "feiyu-worry.png"
        default: "feiyu-sad.png"
        }
        guard artwork?.name != name else { return }
        if usesBundledPlugin {
            if let cached = Self.bundledCache[name] {
                artwork = (name, cached)
                return
            }
            let path = Self.bundledURL(name).path
            if let image = await Task.detached(priority: .utility, operation: {
                guard let raw = UIImage(contentsOfFile: path) else { return nil as UIImage? }
                return Self.decodeArtwork(raw)
            }).value {
                if !Task.isCancelled {
                    Self.bundledCache[name] = image
                    artwork = (name, image)
                }
                return
            }
            guard !Task.isCancelled else { return }
        }

        let url = engine.origin.appendingPathComponent("dsh-feiyu-mood/\(name)")
        var request = engine.request(url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await engine.session.data(for: request),
              !Task.isCancelled, (response as? HTTPURLResponse)?.statusCode == 200,
              let image = await Task.detached(priority: .utility, operation: {
                  guard let raw = UIImage(data: data) else { return nil as UIImage? }
                  return Self.decodeArtwork(raw)
              }).value, !Task.isCancelled else { return }
        artwork = (name, image)
    }

    private func moodDetails(_ snapshot: ChatMoodSnapshot) -> some View {
        List {
            Section {
                LabeledContent {
                    Text(verbatim: "\(snapshot.mood)/100").monospacedDigit()
                } label: {
                    Text(verbatim: "\(snapshot.emoji) \(snapshot.moodLabel)")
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
            if let timeline = snapshot.timeline, !timeline.isEmpty {
                Section("近期心情") {
                    ForEach(Array(timeline.suffix(10).reversed().enumerated()), id: \.offset) { entry in
                        let change = entry.element
                        LabeledContent {
                            Text(verbatim: "\(change.mood)/100").monospacedDigit()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(change.date, format: .dateTime.month().day().hour().minute())
                                if let reason = change.reason, !reason.isEmpty {
                                    Text(verbatim: reason).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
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
}
