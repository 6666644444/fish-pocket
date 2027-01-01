import Foundation
import Observation

/// The stock plugin binds to session IDs. Keep the IDs and display/partner names in its
/// live configuration in sync with the private chat parts and renames of each Bot chosen in Firefly.
@MainActor @Observable
final class MoodBotBindings {
    private static let storageKey = RecoveryProfile.localKey("dsh.chat.mood.botBindings")
    private static let namesStorageKey = RecoveryProfile.localKey("dsh.chat.mood.botNames")
    private static let route = "dsh-feiyu-mood/config"

    private struct SyncSnapshot: Equatable {
        var sessions: [String]
        var botName: String
    }

    private(set) var bots = UserDefaults.standard.dictionary(forKey: MoodBotBindings.storageKey) as? [String: String]
        ?? RecoveryProfile.live?.moods ?? [:]
    private(set) var botNames = UserDefaults.standard.dictionary(forKey: MoodBotBindings.namesStorageKey) as? [String: String] ?? [:]
    @ObservationIgnored private var lastSynced: [String: SyncSnapshot]?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var saving = false
    @ObservationIgnored private var retired = false

    func invalidate() {
        retired = true
        pending?.cancel()
    }

    private func checkActive() throws {
        guard !retired, !Task.isCancelled else { throw CancellationError() }
    }

    nonisolated static func sessionKey(_ value: String) -> String {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.hasPrefix("session-") ? String(key.dropFirst("session-".count)) : key
    }

    nonisolated static func shouldAutoSyncName(_ current: String, previousBotName: String?) -> Bool {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if ["默认", "伙伴", "大肥鱼", "飞鱼", "心情"].contains(trimmed) { return true }
        if trimmed.hasPrefix("心情 ") { return true }
        if let prev = previousBotName?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty, trimmed == prev {
            return true
        }
        return false
    }

    func lastKnownBotName(for botId: String) -> String? {
        botNames[botId]
    }

    func synchronize(_ team: [BotInfo], engine: EngineClient) {
        guard !retired, !bots.isEmpty, pending == nil, !saving else { return }
        let snapshot = Self.snapshot(for: bots, in: team)
        guard !snapshot.isEmpty, snapshot != lastSynced else { return }
        pending = Task {
            defer { pending = nil }
            do {
                _ = try await write([:], following: bots, team: team, engine: engine)
                try checkActive()
                lastSynced = snapshot
                recordBotNames(for: bots, in: team)
            } catch {
                // A plugin may be disabled or still starting. The next team read retries.
            }
        }
    }

    /// On a fresh bundled install, give the first private chat the unused default
    /// slot. Saving any binding (including an empty choice) finishes setup.
    func bindFirstBotIfNeeded(_ bot: BotInfo, engine: EngineClient) async {
        guard !retired, RecoveryProfile.live == nil, !saving, pending == nil, !bot.chatSessions.isEmpty,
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
            let snapshot = Self.snapshot(for: following, in: [bot])
            _ = try await write([:], following: following, team: [bot], engine: engine, current: current)
            try checkActive()
            bots = following
            lastSynced = snapshot
            recordBotNames(for: following, in: [bot])
            UserDefaults.standard.set(following, forKey: Self.storageKey)
        } catch {
            // The open chat retries when the plugin is ready.
        }
    }

    func apply(_ patch: [String: JSON], following: [String: String], bots team: [BotInfo], engine: EngineClient) async throws -> JSON {
        try checkActive()
        guard !saving else {
            throw EngineError(code: nil, message: String(localized: "心情设置正在保存"), detail: .null)
        }
        saving = true
        defer { saving = false }
        await pending?.value
        try checkActive()
        let snapshot = Self.snapshot(for: following, in: team)
        let config = try await write(patch, following: following, team: team, engine: engine)
        try checkActive()
        bots = following
        UserDefaults.standard.set(following, forKey: Self.storageKey)
        lastSynced = snapshot
        recordBotNames(for: following, in: team)
        return config
    }

    private func recordBotNames(for following: [String: String], in team: [BotInfo]) {
        var next = botNames
        var changed = false
        for botId in Set(following.values) {
            guard let name = team.first(where: { $0.id == botId })?.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            if next[botId] != name {
                next[botId] = name
                changed = true
            }
        }
        if changed {
            botNames = next
            UserDefaults.standard.set(next, forKey: Self.namesStorageKey)
        }
    }

    private static func snapshot(for following: [String: String], in team: [BotInfo]) -> [String: SyncSnapshot] {
        following.compactMapValues { id in
            guard let bot = team.first(where: { $0.id == id }), !bot.chatSessions.isEmpty else { return nil }
            return SyncSnapshot(
                sessions: Array(Set(bot.chatSessions.map(sessionKey))).sorted(),
                botName: bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    private func write(
        _ patch: [String: JSON], following: [String: String], team: [BotInfo], engine: EngineClient, current initial: JSON? = nil
    ) async throws -> JSON {
        let current: JSON
        if let initial { current = initial }
        else { current = try await engine.chatPluginRequest(Self.route)["config"] }
        try checkActive()
        var changes = patch
        let slots = changes["slots"] ?? current["slots"]
        let mode = changes["模式"] ?? current["模式"]
        let snapshot = Self.snapshot(for: following, in: team)

        if mode.string != "workspace", !snapshot.isEmpty {
            let valid = Set(slots.array.compactMap { $0["id"].string })
            var assigned: [String: String] = [:]
            for (slot, state) in snapshot where valid.contains(slot) {
                for id in state.sessions { assigned[id] = slot }
            }
            let updated = slots.array.map { original -> JSON in
                guard let slot = original["id"].string else { return original }
                var value = original.object
                var ids = original["sessions"].array.compactMap(\.string).filter {
                    guard let destination = assigned[Self.sessionKey($0)] else { return true }
                    return destination == slot
                }
                var keys = Set(ids.map(Self.sessionKey))
                for id in snapshot[slot]?.sessions ?? [] where keys.insert(id).inserted { ids.append(id) }
                value["sessions"] = .array(ids.map(JSON.string))

                if let botId = following[slot],
                   let botName = snapshot[slot]?.botName,
                   !botName.isEmpty {
                    let prevName = botNames[botId]
                    let currentLabel = value["label"]?.string ?? ""
                    if Self.shouldAutoSyncName(currentLabel, previousBotName: prevName) {
                        value["label"] = .string(botName)
                    }
                    let currentSelfName = value["selfName"]?.string ?? ""
                    if Self.shouldAutoSyncName(currentSelfName, previousBotName: prevName) {
                        value["selfName"] = .string(botName)
                    }
                }
                return .object(value)
            }
            if updated != slots.array { changes["slots"] = .array(updated) }
        }

        // When one followed Bot drives the mood config, also keep top-level default partner name
        // in sync if it hasn't been customized away from default/previous Bot name.
        if changes["selfName"] == nil, following.count == 1, let botId = following.values.first,
           let botName = team.first(where: { $0.id == botId })?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !botName.isEmpty {
            let currentTopSelfName = current["selfName"].string ?? ""
            if Self.shouldAutoSyncName(currentTopSelfName, previousBotName: botNames[botId]) && currentTopSelfName != botName {
                changes["selfName"] = .string(botName)
            }
        }

        guard !changes.isEmpty else { return current }
        return try await engine.chatPluginRequest(Self.route, body: .object(changes))["config"]
    }
}
