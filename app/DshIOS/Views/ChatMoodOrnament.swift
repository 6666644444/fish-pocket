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
        components?.queryItems = [URLQueryItem(name: "key", value: sessionID)]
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
        components?.queryItems = [URLQueryItem(name: "key", value: slot.id)]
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
    @State private var reading = Reading.loading
    @State private var showingDetails = false
    let sessionID: String
    let botID: String?

    private enum Reading: Equatable {
        case loading
        case unavailable
        case loaded(ChatMoodSnapshot?)
    }

    private var snapshot: ChatMoodSnapshot? {
        if case .loaded(let snapshot) = reading { return snapshot }
        return nil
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
        Button {
            showingDetails = true
        } label: {
            Text(verbatim: snapshot.flatMap { $0.emoji.isEmpty ? nil : $0.emoji } ?? "🐟")
                .font(.title3)
                .frame(width: 44, height: 44)
                .floatingGlass(in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("鱼的心情"))
        .accessibilityValue(spokenState)
        .sheet(isPresented: $showingDetails) {
            NavigationStack {
                Group {
                    switch reading {
                    case .loading:
                        ProgressView("加载中")
                    case .unavailable:
                        ContentUnavailableView("加载失败", systemImage: "wifi.exclamationmark")
                    case .loaded(nil):
                        ContentUnavailableView(
                            "未绑定心情", systemImage: "link",
                            description: Text("在网页版的心情插件设置中绑定当前 Bot 或会话。")
                        )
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
        }
        .task(id: "\(sessionID)/\(botID ?? "")/\(app.generation)/\(scenePhase)") {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                do {
                    let next = try await ChatMoodSnapshot.read(engine: app.client, sessionID: sessionID, botID: botID)
                    guard !Task.isCancelled else { return }
                    if reading != .loaded(next) { reading = .loaded(next) }
                } catch {
                    guard !Task.isCancelled else { return }
                    if reading == .loading { reading = .unavailable }
                }
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
            }
        }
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
}
