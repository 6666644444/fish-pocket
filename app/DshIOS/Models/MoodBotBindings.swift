import Foundation
import Observation

/// The stock plugin binds to session IDs. Keep the IDs in its live configuration
/// in sync with the private chat parts of each Bot chosen in Firefly.
@MainActor @Observable
final class MoodBotBindings {
    private static let storageKey = "dsh.chat.mood.botBindings"
    private static let route = "dsh-feiyu-mood/config"
    private(set) var bots = UserDefaults.standard.dictionary(forKey: MoodBotBindings.storageKey) as? [String: String] ?? [:]
    @ObservationIgnored private var lastSessions: [String: [String]]?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var saving = false

    nonisolated static func sessionKey(_ value: String) -> String {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.hasPrefix("session-") ? String(key.dropFirst("session-".count)) : key
    }

    func synchronize(_ team: [BotInfo], engine: EngineClient) {
        guard !bots.isEmpty, pending == nil, !saving else { return }
        let sessions = Self.sessions(for: bots, in: team)
        guard !sessions.isEmpty, sessions != lastSessions else { return }
        pending = Task {
            defer { pending = nil }
            do {
                _ = try await write([:], sessions: sessions, engine: engine)
                lastSessions = sessions
            } catch {
                // A plugin may be disabled or still starting. The next team read retries.
            }
        }
    }

    /// On a fresh bundled install, give the first private chat the unused default
    /// slot. Saving any binding (including an empty choice) finishes setup.
    func bindFirstBotIfNeeded(_ bot: BotInfo, engine: EngineClient) async {
        guard !saving, pending == nil, !bot.chatSessions.isEmpty,
              UserDefaults.standard.object(forKey: Self.storageKey) == nil,
              !FileManager.default.fileExists(atPath: EnginePaths.dshHome.appendingPathComponent("feiyu-mood/config.json").path)
        else { return }
        saving = true
        defer { saving = false }
        do {
            let current = try await engine.chatPluginRequest(Self.route)["config"]
            let slots = current["slots"].array
            guard slots.count == 1, let slot = slots.first, let id = slot["id"].string,
                  current["模式"].string != "workspace", slot["sessions"].array.isEmpty,
                  (slot["bot"].string ?? "").isEmpty, (slot["工作区"].string ?? "").isEmpty,
                  !Task.isCancelled else { return }
            let following = [id: bot.id]
            let sessions = Self.sessions(for: following, in: [bot])
            _ = try await write([:], sessions: sessions, engine: engine, current: current)
            bots = following
            lastSessions = sessions
            UserDefaults.standard.set(following, forKey: Self.storageKey)
        } catch {
            // The open chat retries when the plugin is ready.
        }
    }

    func apply(_ patch: [String: JSON], following: [String: String], bots team: [BotInfo], engine: EngineClient) async throws -> JSON {
        guard !saving else {
            throw EngineError(code: nil, message: String(localized: "心情设置正在保存"), detail: .null)
        }
        saving = true
        defer { saving = false }
        await pending?.value
        let sessions = Self.sessions(for: following, in: team)
        let config = try await write(patch, sessions: sessions, engine: engine)
        bots = following
        UserDefaults.standard.set(following, forKey: Self.storageKey)
        lastSessions = sessions
        return config
    }

    private static func sessions(for following: [String: String], in team: [BotInfo]) -> [String: [String]] {
        following.compactMapValues { id in
            guard let bot = team.first(where: { $0.id == id }), !bot.chatSessions.isEmpty else { return nil }
            return Array(Set(bot.chatSessions.map(sessionKey))).sorted()
        }
    }

    private func write(_ patch: [String: JSON], sessions: [String: [String]], engine: EngineClient, current initial: JSON? = nil) async throws -> JSON {
        let current: JSON
        if let initial { current = initial }
        else { current = try await engine.chatPluginRequest(Self.route)["config"] }
        var changes = patch
        let slots = changes["slots"] ?? current["slots"]
        let mode = changes["模式"] ?? current["模式"]
        if mode.string != "workspace", !sessions.isEmpty {
            let valid = Set(slots.array.compactMap { $0["id"].string })
            var assigned: [String: String] = [:]
            for (slot, ids) in sessions where valid.contains(slot) {
                for id in ids { assigned[id] = slot }
            }
            let updated = slots.array.map { original -> JSON in
                guard let slot = original["id"].string else { return original }
                var value = original.object
                var ids = original["sessions"].array.compactMap(\.string).filter {
                    guard let destination = assigned[Self.sessionKey($0)] else { return true }
                    return destination == slot
                }
                var keys = Set(ids.map(Self.sessionKey))
                for id in sessions[slot] ?? [] where keys.insert(id).inserted { ids.append(id) }
                value["sessions"] = .array(ids.map(JSON.string))
                return .object(value)
            }
            if updated != slots.array { changes["slots"] = .array(updated) }
        }
        guard !changes.isEmpty else { return current }
        return try await engine.chatPluginRequest(Self.route, body: .object(changes))["config"]
    }
}
