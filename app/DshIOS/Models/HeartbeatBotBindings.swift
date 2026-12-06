import Foundation
import Observation
import SwiftUI
import UserNotifications

extension EngineClient {
    /// Invoke an endpoint on `@kanadego/dsh-heartbeat`'s `POST /api/heartbeat` RPC route.
    func heartbeatRPC(_ endpoint: String, args: [String: JSON] = [:]) async throws -> JSON {
        let url = origin.appendingPathComponent("api/heartbeat")
        var request = self.request(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        var payload = args
        payload["endpoint"] = .string(endpoint)
        let envelope: JSON = [
            "type": .string("client-request"),
            "rpcId": .string("ios-\(UUID().uuidString.lowercased())"),
            "payload": .object(payload),
        ]
        request.httpBody = try JSONEncoder().encode(envelope)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw EngineError(code: "HTTP_\(status)", message: String(localized: "心跳请求失败（HTTP \(status)）"), detail: .null)
        }
        let parsed = try JSON.parse(data)
        let result = parsed["result"]
        if result["ok"].bool == true {
            return result["value"]
        }
        let err = result["error"]
        let message = err["message"].string ?? err["code"].string ?? String(localized: "心跳接口返回错误")
        throw EngineError(code: err["code"].string, message: message, detail: err)
    }

    /// Call an HTTP endpoint on `@ssamurias/dsh-fish`'s `/dsh-fish/*` webServer routes.
    /// Note: several upstream read endpoints (such as `/bili/state` when not signed in) legitimately
    /// answer HTTP 200 with `{ "ok": false, "state": "none", "note": "..." }`; only treat non-2xx
    /// responses as transport errors unless `requireOK` is true.
    func fishRequest(
        _ path: String, query: [URLQueryItem] = [], method: String? = nil, body: JSON? = nil, requireOK: Bool = false
    ) async throws -> JSON {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let endpoint = origin.appendingPathComponent("dsh-fish/\(trimmed)")
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw URLError(.badURL) }
        var request = self.request(url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 25
        if let body {
            request.httpMethod = method ?? "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        } else if let method {
            request.httpMethod = method
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let parsed = (try? JSON.parse(data)) ?? .null
        guard (200..<300).contains(status), (!requireOK || parsed["ok"].bool != false) else {
            let msg = parsed["error"].string ?? parsed["why"].string ?? parsed["note"].string ?? String(localized: "大肥鱼插件请求失败（HTTP \(status)）")
            throw EngineError(code: "HTTP_\(status)", message: msg, detail: parsed)
        }
        return parsed
    }
}

/// Keeps `@kanadego/dsh-heartbeat`'s session-based `bindings.json` synchronized with Firefly Bots
/// across ds-bot segment rotations, auto-binds the main Bot on first run, and tracks hidden
/// heartbeat engine-room sessions so they stay out of normal chat lists.
@MainActor
@Observable
final class HeartbeatBotBindings {
    struct BotRule: Codable, Equatable, Hashable {
        var deliver: Bool
        var observe: Bool
    }

    private static let storageKey = "dsh.chat.heartbeat.botBindings.v1"
    private static let seededKey = "dsh.chat.heartbeat.autoBoundMain.v1"

    private(set) var rules: [String: BotRule] = {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: BotRule].self, from: data)
        else { return [:] }
        return decoded
    }()

    /// Engine-room sessions belonging to Heartbeat (excluded from normal chat lists).
    private(set) var hiddenEngineSessionIds: Set<String> = []
    /// Standalone non-Bot sessions/workspaces created by `dsh-fish` before Bot binding.
    private(set) var hiddenFishSessionIds: Set<String> = []
    private(set) var hiddenFishWorkspaceIds: Set<String> = []
    /// Primary session ID of `@ssamurias/dsh-fish` if active.
    private(set) var fishHomeSessionId: String?

    @ObservationIgnored private var lastSyncedTargets: [String: String] = [:]
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var metaTask: Task<Void, Never>?

    func setRule(_ rule: BotRule?, for botId: String, bots: [BotInfo], engine: EngineClient) async throws {
        var next = rules
        if let rule, rule.deliver || rule.observe {
            next[botId] = rule
        } else {
            next.removeValue(forKey: botId)
        }
        try await pushSync(rules: next, bots: bots, engine: engine, removedBotId: rule == nil ? botId : nil)
        rules = next
        persist()
    }

    func synchronize(_ team: [BotInfo], engine: EngineClient) {
        refreshCompanionMeta(engine: engine)
        guard syncTask == nil, !team.isEmpty else { return }
        syncTask = Task {
            defer { syncTask = nil }
            await autoBindMainIfNeeded(team, engine: engine)
            guard !rules.isEmpty else { return }
            let desired = Dictionary(uniqueKeysWithValues: rules.keys.compactMap { botId -> (String, String)? in
                guard let bot = team.first(where: { $0.id == botId }), !bot.sessionId.isEmpty else { return nil }
                return (botId, bot.sessionId)
            })
            guard !desired.isEmpty, desired != lastSyncedTargets else { return }
            do {
                try await pushSync(rules: rules, bots: team, engine: engine, removedBotId: nil)
                lastSyncedTargets = desired
            } catch {
                // Plugin may still be booting; next team refresh retries.
            }
        }
    }

    func refreshCompanionMeta(engine: EngineClient) {
        guard metaTask == nil else { return }
        metaTask = Task {
            defer { metaTask = nil }
            do {
                let meta: JSON = try await LearningClient(engine: engine).call("companion.meta")
                var hidden = Set(meta["heartbeatEngineIds"].array.compactMap(\.string))
                if let status = try? await engine.heartbeatRPC("status"),
                   let homeId = status["homeSessionId"].string, !homeId.isEmpty {
                    hidden.insert(homeId)
                }
                if hidden != hiddenEngineSessionIds { hiddenEngineSessionIds = hidden }
                let fishHiddenSessions = Set(meta["hiddenFishSessionIds"].array.compactMap(\.string))
                if fishHiddenSessions != hiddenFishSessionIds { hiddenFishSessionIds = fishHiddenSessions }
                let fishHiddenWorkspaces = Set(meta["hiddenFishWorkspaceIds"].array.compactMap(\.string))
                if fishHiddenWorkspaces != hiddenFishWorkspaceIds { hiddenFishWorkspaceIds = fishHiddenWorkspaces }
                let fishId = meta["fishHomeSessionId"].string
                if fishId != fishHomeSessionId { fishHomeSessionId = fishId }
            } catch {
                // Optional on first boot.
            }
        }
    }

    private func autoBindMainIfNeeded(_ team: [BotInfo], engine: EngineClient) async {
        guard !UserDefaults.standard.bool(forKey: Self.seededKey), rules.isEmpty else { return }
        guard let mainBot = team.first(where: { !$0.hidden && !$0.sessionId.isEmpty }) else { return }
        do {
            let current = try await engine.heartbeatRPC("bindings.get")
            let existing = current["bindings"].array
            if existing.isEmpty {
                let rule = BotRule(deliver: true, observe: true)
                _ = try await engine.heartbeatRPC("bindings.add", args: [
                    "sessionId": .string(mainBot.sessionId),
                    "deliver": .bool(true),
                    "observe": .bool(true),
                ])
                rules = [mainBot.id: rule]
                lastSyncedTargets = [mainBot.id: mainBot.sessionId]
                persist()
            }
            UserDefaults.standard.set(true, forKey: Self.seededKey)
        } catch {
            // Heartbeat plugin may not be ready yet; retry on next sync.
        }
    }

    private func pushSync(
        rules targetRules: [String: BotRule], bots: [BotInfo], engine: EngineClient, removedBotId: String?
    ) async throws {
        let current = try await engine.heartbeatRPC("bindings.get")
        let bound = current["bindings"].array
        let bySession = Dictionary(uniqueKeysWithValues: bound.compactMap { row -> (String, JSON)? in
            guard let id = row["sessionId"].string else { return nil }
            return (id, row)
        })

        // Remove stale parts or explicitly unbound bot sessions.
        if let removedBotId, let removedBot = bots.first(where: { $0.id == removedBotId }) {
            for sid in removedBot.chatSessions where bySession[sid] != nil {
                _ = try? await engine.heartbeatRPC("bindings.remove", args: ["sessionId": .string(sid)])
            }
        }

        for (botId, rule) in targetRules {
            guard let bot = bots.first(where: { $0.id == botId }), !bot.sessionId.isEmpty else { continue }
            let active = bot.sessionId
            let existing = bySession[active]
            let matches = existing != nil
                && existing?["deliver"].bool == rule.deliver
                && existing?["observe"].bool == rule.observe
            if !matches {
                _ = try await engine.heartbeatRPC("bindings.add", args: [
                    "sessionId": .string(active),
                    "deliver": .bool(rule.deliver),
                    "observe": .bool(rule.observe),
                ])
            }
            // Clean up older segments of this bot so Heartbeat follows the live part only.
            for oldPart in bot.parts where oldPart != active && bySession[oldPart] != nil {
                _ = try? await engine.heartbeatRPC("bindings.remove", args: ["sessionId": .string(oldPart)])
            }
        }
    }

    private func persist() {
        if let encoded = try? JSONEncoder().encode(rules) {
            UserDefaults.standard.set(encoded, forKey: Self.storageKey)
        }
    }
}

/// Binds upstream `@ssamurias/dsh-fish` directly to a selected Firefly Bot so growth memories,
/// Bilibili observations, scheduled wakes, and proactive messages live inside that Bot's chat
/// and follow every Bot segment rotation and rename without opening a separate standalone room.
@MainActor
@Observable
final class FishBotBindings {
    private static let storageKey = "dsh.chat.fish.boundBotId.v1"
    private static let configuredKey = "dsh.chat.fish.configured.v1"

    private struct SyncSnapshot: Equatable {
        var botId: String
        var sessionId: String
        var botName: String
    }

    private(set) var boundBotId: String? = {
        let raw = UserDefaults.standard.string(forKey: storageKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw?.isEmpty == false ? raw : nil
    }()

    @ObservationIgnored private var lastSynced: SyncSnapshot?
    @ObservationIgnored private var syncTask: Task<Void, Never>?

    func setBoundBot(_ botId: String?, bots: [BotInfo], engine: EngineClient, companionMeta: HeartbeatBotBindings? = nil) async throws {
        let cleaned = botId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetId = cleaned?.isEmpty == false ? cleaned : nil
        UserDefaults.standard.set(true, forKey: Self.configuredKey)

        let previousParts = boundBotId
            .flatMap { oldId in bots.first(where: { $0.id == oldId })?.chatSessions } ?? []

        if let targetId, let bot = bots.first(where: { $0.id == targetId }), !bot.sessionId.isEmpty {
            let payload: [String: JSON] = [
                "botId": .string(bot.id),
                "sessionId": .string(bot.sessionId),
                "botName": .string(bot.name),
                "previousSessionIds": .array(previousParts.map(JSON.string)),
            ]
            let _: JSON = try await LearningClient(engine: engine).call("companion.fishBind", payload)
            boundBotId = bot.id
            lastSynced = SyncSnapshot(botId: bot.id, sessionId: bot.sessionId, botName: bot.name)
            UserDefaults.standard.set(bot.id, forKey: Self.storageKey)
        } else {
            let payload: [String: JSON] = [
                "botId": .string(""),
                "sessionId": .string(""),
                "botName": .string(""),
                "previousSessionIds": .array(previousParts.map(JSON.string)),
            ]
            let _: JSON = try await LearningClient(engine: engine).call("companion.fishBind", payload)
            boundBotId = nil
            lastSynced = nil
            UserDefaults.standard.removeObject(forKey: Self.storageKey)
        }
        companionMeta?.refreshCompanionMeta(engine: engine)
    }

    func synchronize(_ team: [BotInfo], engine: EngineClient, companionMeta: HeartbeatBotBindings? = nil) {
        guard syncTask == nil, !team.isEmpty else { return }
        syncTask = Task {
            defer { syncTask = nil }
            await autoBindMainIfNeeded(team, engine: engine, companionMeta: companionMeta)
            guard let targetId = boundBotId,
                  let bot = team.first(where: { $0.id == targetId }),
                  !bot.sessionId.isEmpty else { return }
            let desired = SyncSnapshot(botId: bot.id, sessionId: bot.sessionId, botName: bot.name)
            guard desired != lastSynced else { return }
            do {
                let oldParts = bot.parts.filter { $0 != bot.sessionId }
                let _: JSON = try await LearningClient(engine: engine).call("companion.fishBind", [
                    "botId": .string(bot.id),
                    "sessionId": .string(bot.sessionId),
                    "botName": .string(bot.name),
                    "previousSessionIds": .array(oldParts.map(JSON.string)),
                ])
                lastSynced = desired
                companionMeta?.refreshCompanionMeta(engine: engine)
            } catch {
                // Learning/fish plugin may still be starting; next team refresh retries.
            }
        }
    }

    private func autoBindMainIfNeeded(_ team: [BotInfo], engine: EngineClient, companionMeta: HeartbeatBotBindings?) async {
        guard !UserDefaults.standard.bool(forKey: Self.configuredKey), boundBotId == nil else { return }
        guard let mainBot = team.first(where: { !$0.hidden && !$0.sessionId.isEmpty }) else { return }
        do {
            let current: JSON = try await LearningClient(engine: engine).call("companion.fishBinding")
            if let existingBotId = current["botId"].string, !existingBotId.isEmpty,
               team.contains(where: { $0.id == existingBotId }) {
                boundBotId = existingBotId
                UserDefaults.standard.set(existingBotId, forKey: Self.storageKey)
                UserDefaults.standard.set(true, forKey: Self.configuredKey)
                return
            }
            let _: JSON = try await LearningClient(engine: engine).call("companion.fishBind", [
                "botId": .string(mainBot.id),
                "sessionId": .string(mainBot.sessionId),
                "botName": .string(mainBot.name),
                "previousSessionIds": .array([]),
            ])
            boundBotId = mainBot.id
            lastSynced = SyncSnapshot(botId: mainBot.id, sessionId: mainBot.sessionId, botName: mainBot.name)
            UserDefaults.standard.set(mainBot.id, forKey: Self.storageKey)
            UserDefaults.standard.set(true, forKey: Self.configuredKey)
            companionMeta?.refreshCompanionMeta(engine: engine)
        } catch {
            // Engine not ready yet; next sync retries.
        }
    }
}

/// Reports foreground/background state to the engine companion bridge so proactive
/// notifications fire only while the user is away from the app.
@MainActor
final class CompanionLifecycleSync {
    static let shared = CompanionLifecycleSync()
    private var desired = "foreground"
    private var delivered: String?
    private var send: (@MainActor (String) async throws -> Void)?
    private(set) var synchronization: Task<Void, Never>?

    func engineConnected(send: @escaping @MainActor (String) async throws -> Void) {
        synchronization?.cancel()
        synchronization = nil
        delivered = nil
        self.send = send
        synchronize()
    }

    func scenePhaseChanged(to phase: ScenePhase) {
        desired = phase == .active ? "foreground" : "background"
        synchronize()
    }

    private func synchronize() {
        guard synchronization == nil, delivered != desired, let send else { return }
        synchronization = Task {
            defer { if !Task.isCancelled { synchronization = nil } }
            while !Task.isCancelled, delivered != desired {
                let state = desired
                do { try await send(state) }
                catch {
                    guard !Task.isCancelled else { return }
                    // The server may have applied the update before the connection failed.
                    delivered = nil
                    if state == desired { return }
                    continue
                }
                guard !Task.isCancelled else { return }
                delivered = state
            }
        }
    }
}

/// Routes taps on agent/companion local notifications directly to the matching Bot or session.
final class CompanionNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = CompanionNotificationDelegate()

    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let botId = info["botId"] as? String
        let sessionId = info["sessionId"] as? String
        Task { @MainActor in
            if let botId, !botId.isEmpty {
                LinkInbox.shared.request = LinkRequest(link: .bot(botId))
            } else if let sessionId, !sessionId.isEmpty {
                LinkInbox.shared.request = LinkRequest(link: .session(sessionId))
            }
        }
        completionHandler()
    }
}
