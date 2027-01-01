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

    private static var storageKey: String { RecoveryProfile.localKey("dsh.chat.heartbeat.botBindings.v1") }
    private static var seededKey: String { RecoveryProfile.localKey("dsh.chat.heartbeat.autoBoundMain.v1") }

    // Keep v1 as the source of enabled permissions for older builds. The ledger remembers
    // explicit OFF and sessions we might have enabled, even across a lost response or rotation.
    private static var ledgerKey: String { RecoveryProfile.localKey("dsh.chat.heartbeat.bindingLedger.v2") }
    private struct Record: Codable, Equatable {
        var disabled = false
        var verifiedOff = false
        var sessions: Set<String> = []
        var stamps: [String: String] = [:]
        var removalReceipts: Set<String> = []
        // Optional for pre-existing v2 ledgers. A retry cannot adopt an intervening
        // permission generation just because it kept the original addedAt.
        var removalLeases: [String: JSON]?
    }

    private(set) var rules: [String: BotRule] = [:]
    private(set) var pending = false
    private(set) var saving = false
    private(set) var engineSessions: Set<String>?
    @ObservationIgnored private var records: [String: Record] = [:]
    @ObservationIgnored private(set) var readable = true

    init() {
        let defaults = UserDefaults.standard
        do {
            if defaults.object(forKey: Self.ledgerKey) != nil {
                records = try JSONDecoder().decode([String: Record].self, from: defaults.data(forKey: Self.ledgerKey) ?? Data())
            }
            if defaults.object(forKey: Self.storageKey) != nil {
                let saved = try JSONDecoder().decode([String: BotRule].self, from: defaults.data(forKey: Self.storageKey) ?? Data())
                for (id, rule) in saved where records[id]?.disabled != true {
                    if rule.deliver || rule.observe { rules[id] = rule }
                    else { records[id, default: Record()].disabled = true }
                }
                // A previous build may have been installed and switched off a v1 rule.
                for id in records.keys where rules[id] == nil { records[id]?.disabled = true }
            }
            pending = !rules.isEmpty || records.values.contains { $0.disabled && !$0.verifiedOff || !$0.removalReceipts.isEmpty }
        } catch {
            // An unreadable old preference is not a new install. Do not overwrite or re-seed it.
            readable = false
            pending = true
        }
    }

    /// Engine-room sessions belonging to Heartbeat (excluded from normal chat lists).
    private(set) var hiddenEngineSessionIds: Set<String> = []
    /// Standalone non-Bot sessions/workspaces created by `dsh-fish` before Bot binding.
    private(set) var hiddenFishSessionIds: Set<String> = []
    private(set) var hiddenFishWorkspaceIds: Set<String> = []
    /// Primary session ID of `@ssamurias/dsh-fish` if active.
    private(set) var fishHomeSessionId: String?

    private struct Target: Equatable {
        let id: String
        let active: String
        let parts: [String]
        let hidden: Bool

        init(_ bot: BotInfo) {
            id = bot.id; active = bot.sessionId; parts = bot.parts; hidden = bot.hidden
        }
    }

    // One local engine per process. A replacement model also waits for the old request already
    // on the wire; cancelling its URLSession would not guarantee that the plugin cancelled it.
    private static var lastWriter: Task<Void, Error>?
    @ObservationIgnored private var syncTask: Task<Void, Error>?
    @ObservationIgnored private var metaTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var retired = false
    @ObservationIgnored private var lastTeam: [Target]?
    @ObservationIgnored private var retryAfter: ContinuousClock.Instant?

    func invalidate() {
        retired = true
        saving = false
        generation += 1
        metaTask?.cancel()
    }

    func setRule(_ rule: BotRule?, for botId: String, bots: [BotInfo], engine: EngineClient) async throws {
        guard !retired, !botId.isEmpty else { throw CancellationError() }
        guard readable else { throw URLError(.cannotDecodeContentData) }
        let enabled = rule.flatMap { $0.deliver || $0.observe ? $0 : nil }
        if enabled != nil && !bots.contains(where: { $0.id == botId && !$0.sessionId.isEmpty }) {
            throw URLError(.resourceUnavailable)
        }
        // Record the user's intent synchronously. A network failure must never restore permission.
        let bot = bots.first { $0.id == botId }
        if records[botId] == nil, rules[botId] != nil, let bot, !bot.sessionId.isEmpty,
           bots.filter({ $0.chatSessions.contains(bot.sessionId) }).count == 1 {
            // A v1 rule may be switched off while offline and lose its segment on restart.
            records[botId] = Record(sessions: [bot.sessionId])
        }
        rules[botId] = enabled
        records[botId, default: Record()].disabled = enabled == nil
        if enabled != nil || engineSessions?.isDisjoint(with: bot?.chatSessions ?? []) == false {
            records[botId]?.verifiedOff = false
        }
        try persist()
        let task = enqueue(bots.map(Target.init), engine: engine)
        let token = generation
        try await task.value
        try check(token)
    }

    func synchronize(_ team: [BotInfo], engine: EngineClient, retry: Bool = false) {
        guard !retired else { return }
        refreshCompanionMeta(engine: engine)
        guard readable else { return }
        let targets = team.map(Target.init)
        guard !rules.isEmpty || !records.isEmpty || (canSeed && !targets.isEmpty) else { return }
        if targets == lastTeam {
            guard syncTask == nil, pending, retry || retryAfter.map({ .now >= $0 }) != false else { return }
        }
        enqueue(targets, engine: engine)
    }

    private var canSeed: Bool {
        RecoveryProfile.live == nil && rules.isEmpty && records.isEmpty && !UserDefaults.standard.bool(forKey: Self.seededKey)
            && UserDefaults.standard.object(forKey: Self.storageKey) == nil
    }

    @discardableResult
    private func enqueue(_ team: [Target], engine: EngineClient) -> Task<Void, Error> {
        generation += 1
        let token = generation
        let previous = Self.lastWriter
        lastTeam = team
        saving = true
        pending = true
        let task = Task<Void, Error> { @MainActor in
            _ = await previous?.result
            try check(token)
            defer {
                if generation == token { saving = false; syncTask = nil }
            }
            do {
                try await reconcile(team, engine: engine, token: token)
                try check(token)
                pending = false
            } catch {
                if token == generation { retryAfter = .now.advanced(by: .seconds(15)) }
                throw error
            }
        }
        syncTask = task
        Self.lastWriter = task
        return task
    }

    private func check(_ token: Int) throws {
        guard !retired, token == generation else { throw CancellationError() }
    }

    func refreshCompanionMeta(engine: EngineClient) {
        guard !retired, metaTask == nil else { return }
        metaTask = Task {
            defer { metaTask = nil }
            do {
                let meta: JSON = try await LearningClient(engine: engine).call("companion.meta")
                var hidden = Set(meta["heartbeatEngineIds"].array.compactMap(\.string))
                if let status = try? await engine.heartbeatRPC("status"),
                   let homeId = status["homeSessionId"].string, !homeId.isEmpty {
                    hidden.insert(homeId)
                }
                guard !retired else { return }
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

    private static func rows(_ reply: JSON) throws -> [String: JSON] {
        guard case .array(let list) = reply["bindings"] else { throw URLError(.badServerResponse) }
        var rows: [String: JSON] = [:]
        for row in list {
            guard let id = row["sessionId"].string, !id.isEmpty, rows[id] == nil else {
                throw URLError(.badServerResponse)
            }
            rows[id] = row
        }
        return rows
    }

    // Upstream 2.3.0 has four required fields. Firefly epochs are additive;
    // never interpret a partial marker, a new schema or a missing stamp as a lease.
    private static func removable(_ row: JSON) -> Bool {
        let fields = row.object
        let supported: Set<String> = ["sessionId", "addedAt", "deliver", "observe",
                                      "fireflyDeliverEpoch", "fireflyObserveEpoch", "fireflyObserveFrom"]
        guard supported.isSuperset(of: fields.keys),
              let id = row["sessionId"].string, id.hasPrefix("session-"), id.count > 8,
              let stamp = row["addedAt"].string, !stamp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              row["deliver"].bool != nil, row["observe"].bool != nil,
              (fields["fireflyObserveEpoch"] != nil) == (fields["fireflyObserveFrom"] != nil)
        else { return false }
        for name in ["fireflyDeliverEpoch", "fireflyObserveEpoch"] where fields[name] != nil {
            guard let epoch = row[name].string, !epoch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        }
        if let value = fields["fireflyObserveFrom"], !value.isNull {
            guard let n = value.double, n >= 0, n <= 9_007_199_254_740_991, n.rounded() == n else { return false }
        }
        return true
    }

    func inspect(engine: EngineClient) async throws {
        let token = generation
        let reply = try await engine.heartbeatRPC("bindings.get")
        guard !retired, token == generation, !saving else { return }
        engineSessions = Set(try Self.rows(reply).keys)
    }

    private func reconcile(_ team: [Target], engine: EngineClient, token: Int) async throws {
        func rpc(_ name: String, _ args: [String: JSON] = [:]) async throws -> JSON {
            try check(token)
            let result = try await engine.heartbeatRPC(name, args: args)
            try check(token)
            return result
        }
        func matches(_ row: JSON?, _ id: String, _ rule: BotRule) -> Bool {
            row?["sessionId"].string == id && row?["deliver"].bool == rule.deliver && row?["observe"].bool == rule.observe
        }

        let before = try Self.rows(await rpc("bindings.get"))
        try check(token)
        engineSessions = Set(before.keys)
        if canSeed, let main = team.first(where: { !$0.hidden && !$0.id.isEmpty && !$0.active.isEmpty }) {
            if before.isEmpty {
                rules[main.id] = BotRule(deliver: true, observe: true)
                try persist()
            } else {
                UserDefaults.standard.set(true, forKey: Self.seededKey)
            }
        }

        var owners: [String: Set<String>] = [:]
        for bot in team {
            for sid in bot.parts + [bot.active] { owners[sid, default: []].insert(bot.id) }
        }
        for (id, record) in records {
            for sid in record.sessions { owners[sid, default: []].insert(id) }
        }
        var desired: [String: String] = [:]
        var removals: [String: String] = [:]
        var failed = false
        let oldRecords = records
        for id in Set(rules.keys).union(records.keys) {
            let bots = team.filter { $0.id == id }
            guard !id.isEmpty, bots.count <= 1 else { failed = true; continue }
            let bot = bots.first
            if rules[id] != nil {
                guard let active = bot?.active, active.hasPrefix("session-"), owners[active] == [id] else {
                    failed = true; continue
                }
                desired[id] = active
            }
            var record = records[id] ?? Record()
            let candidates = Set((bot?.parts ?? []) + [bot?.active ?? ""]).union(record.sessions)
            for sid in candidates {
                guard let row = before[sid] else { continue }
                // addedAt changes on a new binding, not on a permission update.
                guard !record.verifiedOff, sid.hasPrefix("session-"), owners[sid] == [id],
                      record.stamps[sid] == nil || record.stamps[sid] == row["addedAt"].string else {
                    failed = true; continue
                }
                record.sessions.insert(sid)
                record.stamps[sid] = row["addedAt"].string
                record.removalReceipts.remove(sid)
                record.verifiedOff = false
                if desired[id] != sid {
                    guard Self.removable(row), record.removalLeases?[sid] == nil || record.removalLeases?[sid] == row else {
                        failed = true; continue
                    }
                    if record.removalLeases == nil { record.removalLeases = [:] }
                    record.removalLeases?[sid] = row
                    removals[sid] = id
                } else {
                    record.removalLeases?.removeValue(forKey: sid)
                }
            }
            records[id] = record
        }
        if records != oldRecords { try persist() }

        // Removing the Heartbeat home would also reset its engine room. Only remove observed,
        // exclusively owned bindings; positively acknowledge each, then independently read back.
        var after = before
        if !removals.isEmpty {
            let status = try await rpc("status")
            guard let home = status.object["homeSessionId"], home.isNull || home.string != nil else {
                throw URLError(.badServerResponse)
            }
            let latest = try Self.rows(await rpc("bindings.get"))
            for (sid, id) in removals {
                guard home.string != sid, let expected = records[id]?.removalLeases?[sid], latest[sid] == expected
                else { failed = true; continue }
                do {
                    // Only this endpoint supports conditional removal. A legacy plugin must
                    // leave the local opt-out pending rather than receive an unconditional delete.
                    let reply = try await rpc("bindings.removeIfCurrent", [
                        "sessionId": .string(sid), "expected": expected, "homeSessionId": home,
                    ])
                    try check(token)
                    guard reply["removed"].bool == true, reply["homeReset"].bool == false,
                          reply["receipt"] == expected else {
                        failed = true; continue
                    }
                    records[id]?.removalReceipts.insert(sid)
                    try persist()
                } catch {
                    try check(token)
                    failed = true
                }
            }
            after = try Self.rows(await rpc("bindings.get"))
            try check(token)
            engineSessions = Set(after.keys)
            guard Set(before.keys).subtracting(removals.keys).isSubset(of: after.keys) else {
                throw URLError(.badServerResponse)
            }
        }
        // 2.3.0 also returns [] on a storage read error. Absence alone is not a receipt.
        for (id, var record) in records {
            for sid in record.removalReceipts where after[sid] == nil && desired[id] != sid {
                record.sessions.remove(sid)
                record.stamps.removeValue(forKey: sid)
                record.removalLeases?.removeValue(forKey: sid)
                record.removalReceipts.remove(sid)
                if record.disabled && record.sessions.isEmpty { record.verifiedOff = true }
            }
            if record.disabled && !record.verifiedOff { failed = true }
            if record.sessions.contains(where: { $0 != desired[id] }) { failed = true }
            records[id] = record
        }
        if records != oldRecords { try persist() }

        var added: Set<String> = []
        for (id, sid) in desired {
            guard let rule = rules[id], !matches(after[sid], sid, rule) else { continue }
            // Never duplicate a reminder when the previous one's removal is unconfirmed.
            // Do not replace an ambiguous empty read or a different lease with a fresh add.
            if let record = records[id],
               (after[sid] == nil && record.sessions.contains(where: { $0 != sid })
                || record.stamps[sid] != nil && record.stamps[sid] != after[sid]?["addedAt"].string) {
                failed = true; continue
            }
            // Persist the potential target before sending. A lost ACK must not lose the target.
            records[id]?.sessions.insert(sid)
            records[id]?.removalReceipts.remove(sid)
            try persist()
            added.insert(id)
            do {
                let reply = try await rpc("bindings.add", [
                    "sessionId": .string(sid), "deliver": .bool(rule.deliver), "observe": .bool(rule.observe),
                ])
                try check(token)
                if !matches(reply, sid, rule) { failed = true }
            } catch {
                try check(token)
                failed = true
            }
        }
        if !added.isEmpty {
            let confirmed = try Self.rows(await rpc("bindings.get"))
            try check(token)
            engineSessions = Set(confirmed.keys)
            guard Set(after.keys).isSubset(of: confirmed.keys) else { throw URLError(.badServerResponse) }
            for id in added {
                guard let sid = desired[id], let rule = rules[id], matches(confirmed[sid], sid, rule),
                      records[id]?.stamps[sid] == nil || records[id]?.stamps[sid] == confirmed[sid]?["addedAt"].string
                else { failed = true; continue }
                records[id]?.stamps[sid] = confirmed[sid]?["addedAt"].string
            }
            try persist()
            after = confirmed
        }
        for (sid, ids) in owners where after[sid] != nil {
            if ids.contains(where: { records[$0] != nil && desired[$0] != sid }) { failed = true }
        }
        if failed { throw URLError(.cannotParseResponse) }
    }

    private func persist() throws {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: Self.seededKey)
        defaults.set(try JSONEncoder().encode(records), forKey: Self.ledgerKey)
        defaults.set(try JSONEncoder().encode(rules), forKey: Self.storageKey)
    }
}

/// Binds upstream `@ssamurias/dsh-fish` directly to a selected Firefly Bot so growth memories,
/// Bilibili observations, scheduled wakes, and proactive messages live inside that Bot's chat
/// and follow every Bot segment rotation and rename without opening a separate standalone room.
@MainActor
@Observable
final class FishBotBindings {
    private static let storageKey = RecoveryProfile.localKey("dsh.chat.fish.boundBotId.v1")
    private static let configuredKey = RecoveryProfile.localKey("dsh.chat.fish.configured.v1")

    private struct SyncSnapshot: Equatable {
        var botId: String
        var sessionId: String
        var botName: String
    }

    private(set) var boundBotId: String? = {
        let raw = UserDefaults.standard.string(forKey: storageKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw?.isEmpty == false ? raw : nil
    }()

    enum SyncState: Equatable {
        case idle, saving, pending, active, degraded, failed
    }

    private(set) var state: SyncState = .idle
    private(set) var requestedBotId: String?
    @ObservationIgnored private var lastSynced: SyncSnapshot?
    @ObservationIgnored private var syncTask: Task<Void, Error>?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var latestBots: [BotInfo] = []
    @ObservationIgnored private var inspectedBinding = false
    @ObservationIgnored private var retired = false

    // Every AppModel belongs to a single EngineConnection generation.
    func invalidate() {
        retired = true
        revision += 1
        syncTask?.cancel()
        syncTask = nil
        lastSynced = nil
    }

    static func receiptState(_ reply: JSON, botId: String?, sessionId: String?) -> SyncState {
        guard reply["ok"].bool == true, reply["persisted"].bool == true,
              reply["bound"].bool == (botId != nil), reply["botId"].string == botId,
              reply["sessionId"].string == sessionId else { return .failed }
        if reply["runtimeState"].string == "degraded" { return .degraded }
        // equipClaimed returns zero on an already equipped or still cold agent.
        guard reply["runtimeState"].string == "active", reply["liveLoaded"].bool == true,
              reply["identityReady"].bool == true, reply["scopeReady"].bool == true else { return .pending }
        return .active
    }

    func setBoundBot(_ botId: String?, bots: [BotInfo], engine: EngineClient, companionMeta: HeartbeatBotBindings? = nil) async throws {
        guard !retired else { throw CancellationError() }
        let target = botId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let target, target.isEmpty || !bots.contains(where: { $0.id == target && !$0.sessionId.isEmpty }) {
            throw URLError(.resourceUnavailable)
        }
        latestBots = bots
        try await enqueue(target, manual: true, engine: engine, companionMeta: companionMeta).value
    }

    func synchronize(_ team: [BotInfo], engine: EngineClient, companionMeta: HeartbeatBotBindings? = nil) {
        guard !retired else { return }
        latestBots = team
        guard syncTask == nil, !team.isEmpty else { return }
        if inspectedBinding {
            guard let target = boundBotId else {
                if state == .pending || state == .degraded {
                    enqueue(nil, manual: false, engine: engine, companionMeta: companionMeta)
                }
                return
            }
            guard let bot = team.first(where: { $0.id == target }), !bot.sessionId.isEmpty else {
                state = .pending
                lastSynced = nil
                return
            }
            guard lastSynced != snapshot(bot) else { return }
        }
        enqueue(boundBotId, manual: false, engine: engine, companionMeta: companionMeta)
    }

    private func snapshot(_ bot: BotInfo) -> SyncSnapshot {
        SyncSnapshot(botId: bot.id, sessionId: bot.sessionId, botName: bot.name)
    }

    @discardableResult
    private func enqueue(_ requested: String?, manual: Bool, engine: EngineClient, companionMeta: HeartbeatBotBindings?) -> Task<Void, Error> {
        let previous = syncTask
        revision += 1
        let token = revision
        requestedBotId = requested
        state = .saving
        lastSynced = nil
        let task = Task<Void, Error> { @MainActor in
            // Wait out any request already on the wire. Stale retries and replies
            // cannot publish state or submit another binding after a new choice.
            _ = try? await previous?.value
            defer { if token == revision { syncTask = nil } }
            let client = LearningClient(engine: engine)
            var target = requested
            var persisted = false
            for delay in [0, 300, 1200] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                guard token == revision, !Task.isCancelled else { throw CancellationError() }
                do {
                    if !manual && !inspectedBinding {
                        let current: JSON = try await client.call("companion.fishBinding")
                        guard token == revision else { throw CancellationError() }
                        guard current["unreadable"].bool != true else {
                            throw URLError(.cannotDecodeContentData)
                        }
                        if current["persisted"].bool == true {
                            target = current["botId"].string
                            boundBotId = target
                        } else if RecoveryProfile.live == nil, !UserDefaults.standard.bool(forKey: Self.configuredKey), target == nil {
                            guard let first = latestBots.first(where: { !$0.hidden && !$0.sessionId.isEmpty }) else {
                                state = .pending
                                return
                            }
                            target = first.id
                        } else if target == nil {
                            inspectedBinding = true
                            state = .idle
                            return
                        }
                        requestedBotId = target
                    }
                    let bot = latestBots.first { $0.id == target }
                    if target != nil && (bot?.sessionId.isEmpty ?? true) {
                        state = .pending
                        if manual { throw URLError(.resourceUnavailable) }
                        return
                    }
                    let old = latestBots.first { $0.id == boundBotId }?.chatSessions ?? []
                    let prior = Set(old + (bot?.parts ?? [])).filter { $0 != bot?.sessionId }
                    let reply: JSON = try await client.call("companion.fishBind", [
                        "botId": .string(target ?? ""), "sessionId": .string(bot?.sessionId ?? ""),
                        "botName": .string(bot?.name ?? ""), "previousSessionIds": .array(prior.map(JSON.string)),
                    ])
                    guard token == revision else { throw CancellationError() }
                    let outcome = Self.receiptState(reply, botId: target, sessionId: bot?.sessionId)
                    guard outcome != .failed else { throw URLError(.badServerResponse) }
                    persisted = true
                    inspectedBinding = true
                    boundBotId = target
                    UserDefaults.standard.set(target, forKey: Self.storageKey)
                    UserDefaults.standard.set(true, forKey: Self.configuredKey)
                    companionMeta?.refreshCompanionMeta(engine: engine)
                    let latest = latestBots.first { $0.id == target }
                    if bot.map(snapshot) != latest.map(snapshot) {
                        state = .pending
                        continue
                    }
                    state = outcome
                    if outcome == .active {
                        lastSynced = bot.map(snapshot)
                        return
                    }
                    if ["disabled", "removed", "user-version", "repair-failed"].contains(reply["reason"].string ?? "") {
                        return
                    }
                } catch {
                    guard token == revision, !Task.isCancelled else { throw CancellationError() }
                    state = persisted ? .degraded : .failed
                    if delay == 1200 { throw error }
                }
            }
        }
        syncTask = task
        return task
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
        completionHandler(notification.request.identifier.hasPrefix("fish-turn-") ? [] : [.banner, .sound])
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
