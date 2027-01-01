import Foundation

/// A log associated with a private Bot, a group member or a task must never
/// surface as an ordinary chat after an import. Move complete graphs only.
enum RecoveryRoster {
    typealias Index = MigrationChats
    typealias Object = Index.Object
    typealias Table = [String: Object]
    typealias Issue = MigrationRestore.Issue

    private static func strings(_ value: Any?) throws -> [String] {
        if value == nil { return [] }
        guard let items = value as? [String], items.allSatisfy(Index.identifier) else { throw Issue.incompatible }
        return items
    }

    private static func records(_ value: Any?) throws -> [Object] {
        if value == nil { return [] }
        guard let list = value as? [Object] else { throw Issue.incompatible }
        return list
    }

    private static func owners(_ state: Object) throws -> [String: String] {
        var index = [String: String]()
        func register(_ value: Any?, _ owner: String) throws {
            guard let value else { return }
            let id = (value as? Object)?["id"] ?? value
            guard let sid = id as? String, Index.identifier(sid) else { throw Issue.incompatible }
            if let prior = index[sid], prior != owner { throw Issue.conflict }
            index[sid] = owner
        }
        func segments(_ value: Any?, _ owner: String) throws {
            guard let value else { return }
            guard let list = value as? [Any] else { throw Issue.incompatible }
            for part in list { try register((part as? Object)?["sessionId"] ?? part, owner) }
        }
        func base(_ item: Object, _ key: String, _ owner: String) throws {
            guard (item["id"] as? String ?? key) == key else { throw Issue.incompatible }
            try register(key, owner)
            try register(item["sessionId"], owner)
            try segments(item["parts"], owner)
            try segments(item["ownParts"], owner)
        }
        for (id, bot) in state["bots"] as? Table ?? [:] {
            let owner = "bot/" + id
            try base(bot, id, owner)
            try segments(bot["segments"], owner)
            for part in try records(bot["openParts"]) {
                try register(part["sessionId"], owner)
                try segments(part["segments"], owner)
            }
            for task in try records(bot["tasks"]) {
                let taskOwner = "task/" + id + "/" + (task["id"] as? String ?? "")
                try register(task["sessionId"], taskOwner)
                try segments(task["segments"], taskOwner)
            }
        }
        for (id, room) in state["rooms"] as? Table ?? [:] {
            try base(room, id, "room/" + id)
            for field in ["sessions", "segments"] {
                guard let members = room[field] else { continue }
                guard let table = members as? Object else { throw Issue.incompatible }
                for (member, value) in table {
                    guard Index.identifier(member) else { throw Issue.incompatible }
                    let owner = "member/" + id + "/" + member
                    if field == "sessions" { try register(value, owner) }
                    else { try segments(value, owner) }
                }
            }
        }
        for archive in try records(state["privateArchives"]) {
            guard let id = archive["id"] as? String else { throw Issue.incompatible }
            try base(archive, id, "archive/" + id)
            try segments(archive["sessionIds"], "archive/" + id)
        }
        return index
    }

    /// The primary owns account choices, tools and grants. Whitelist identity
    /// and history fields so a future automation field cannot silently cross.
    private static func dialogue(_ item: Object, room: Bool) throws -> Object {
        let common: Set<String> = ["id", "name", "role", "avatar", "color", "instructions", "createdAt",
                                   "sessionId", "parts", "segments", "private", "hidden", "mentionNames"]
        let allowed = room ? common.union(["ownParts", "sessions", "members", "admin", "mode", "notice", "named"])
                           : common.union(["model", "effort", "openParts"])
        var copy = item.filter { allowed.contains($0.key) }
        guard try records(item["tasks"]).isEmpty else { throw Issue.incompatible }
        if !room {
            copy["capabilities"] = [String]()
            copy["packs"] = [String]()
        }
        return copy
    }

    // A donor may have a former standalone Fish hidden by its binding.
    // Retain only its visibility flag. Never make it a new active binding.
    private static let hiddenFile = "fish-internal-sessions.json"
    static func internalSessions(_ root: URL) throws -> Set<String> {
        let obj = try Index.object(root, hiddenFile)
        return Set(try strings(obj["sessionIds"]))
    }

    static let internalAtBoot: Set<String> = {
        guard MigrationStore.boot != .blocked else { return [] }
        return (try? internalSessions(MigrationStore.live.data)) ?? []
    }()

    struct Plan {
        let bots: Set<String>
        let internalIDs: Set<String>
        let state: Object
        let known: Object
        let spaces: Object
    }

    static func plan(primary: Index, donor: Index, from source: URL, into target: URL) throws -> Plan {
        let fresh = donor.ids.subtracting(primary.ids)
        let incoming = donor.roster
        var state = primary.roster
        var bots = state["bots"] as? Table ?? [:]
        var rooms = state["rooms"] as? Table ?? [:]
        let newBots = donor.botIDs.subtracting(primary.botIDs)
        let before = try owners(state), other = try owners(incoming)
        let all = Set(before.keys).union(other.keys).union(primary.ids).union(donor.ids)
        guard all.count == Set(all.map { $0.lowercased() }).count else { throw Issue.conflict }
        for (id, bot) in incoming["bots"] as? Table ?? [:] where bots[id] == nil {
            // Transplant the identity and dialogue, never enroll a new
            // background job or inherit the donor's tool permissions.
            bots[id] = try dialogue(bot, room: false)
        }
        for (id, room) in incoming["rooms"] as? Table ?? [:] where rooms[id] == nil {
            let members = try strings(room["members"])
            guard members.allSatisfy({ bots[$0] != nil }) else { throw Issue.conflict }
            guard members.allSatisfy({ bots[$0]?["private"] as? Bool != true }) else { throw Issue.conflict }
            rooms[id] = try dialogue(room, room: true)
        }
        let spaces = try workspace(primary: primary, fresh: fresh, from: source, into: target)
        if !bots.isEmpty || !rooms.isEmpty {
            var main = try strings(state["mainBotIds"])
            if state["mainBotIds"] == nil, let first = state["mainBotId"] as? String, primary.botIDs.contains(first) {
                main = [first]
            }
            // Never promote a donor over a device Bot, including an intentionally private one.
            if primary.botIDs.isEmpty {
                let candidates = try strings(incoming["mainBotIds"] ?? (incoming["mainBotId"] as? String).map { [$0] })
                main = candidates.filter {
                    newBots.contains($0) && bots[$0]?["private"] as? Bool != true && bots[$0]?["hidden"] as? Bool != true
                }
            }
            state["version"] = 1
            state["mainBotIds"] = main
            state["bots"] = bots
            state["rooms"] = rooms
            if state["workspaceId"] == nil, let id = incoming["workspaceId"] as? String {
                state["workspaceId"] = spaces.remap[id] ?? id
            }
            let revision = state["revision"] as? Int ?? 0
            guard revision >= 0, revision < Int.max else { throw Issue.incompatible }
            state["revision"] = revision + 1
        }
        let after = try owners(state)
        for sid in primary.ids where before[sid] != after[sid] { throw Issue.conflict }
        for sid in fresh where other[sid] != after[sid] { throw Issue.conflict }
        for sid in donor.ids.intersection(primary.ids) where before[sid] != other[sid] { throw Issue.conflict }
        var known = try Index.object(target, "bot-team.json")
        let otherKnown = try Index.object(source, "bot-team.json")
        var hidden = Set(try strings(known["sessionIds"]))
        // The live team overwrites bot-team.json after boot. Its cache alone
        // cannot protect logs that the authoritative roster no longer owns.
        for sid in try strings(otherKnown["sessionIds"]) where fresh.contains(sid) && after[sid] == nil {
            throw Issue.conflict
        }
        let binding = try Index.object(source, "root/home/dsh/.dsh-fish/firefly-bot-binding.json")
        var internalIDs = try internalSessions(target).intersection(primary.ids)
        let carried = try internalSessions(source).intersection(fresh).subtracting(after.keys)
        internalIDs.formUnion(carried)
        if let detached = binding["standaloneSessionId"] as? String, fresh.contains(detached), after[detached] == nil {
            internalIDs.insert(detached)
        }
        hidden.formUnion(after.keys)
        if !hidden.isEmpty {
            known["sessionIds"] = hidden.sorted()
            if let workspace = state["workspaceId"] as? String { known["workspaceId"] = workspace }
        }
        return Plan(bots: newBots, internalIDs: internalIDs, state: state, known: known, spaces: spaces.json)
    }

    /// Workspace IDs are installation-local. The engine requires one record
    /// per canonical path and exactly one registry slot per session.
    private static func workspace(primary: Index, fresh: Set<String>, from source: URL, into target: URL)
        throws -> (json: Object, remap: [String: String]) {
        let src = try Index.object(source, Index.spaces)
        var dest = try Index.object(target, Index.spaces)
        if src.isEmpty { return ([:], [:]) }
        if dest.isEmpty && primary.ids.isEmpty { dest = src }
        // An uninitialized registry is bootstrapped from the log headers.
        if dest.isEmpty { return ([:], [:]) }
        guard let version = (dest["unit"] as? Object)?["version"] as? Int,
              [1, 2].contains(version), (src["unit"] as? Object)?["version"] as? Int == version,
              let sourceTables = src["tables"] as? Object, let rows = sourceTables["workspaces"] as? Table,
              let fromGlobal = src["global"] as? Object,
              var tables = dest["tables"] as? Object, var local = tables["workspaces"] as? Table,
              var global = dest["global"] as? Object,
              global["pendingMutation"] == nil, fromGlobal["pendingMutation"] == nil
        else { throw Issue.incompatible }
        var order = try strings(global["workspaceIds"])
        let sourceOrder = try strings(fromGlobal["workspaceIds"])
        guard Set(order) == Set(local.keys), order.count == local.count,
              Set(sourceOrder) == Set(rows.keys), sourceOrder.count == rows.count else { throw Issue.conflict }
        var paths = [String: String](), assigned = [String: String](), remap = [String: String]()
        for (id, row) in local {
            guard let path = row["path"] as? String, paths[path] == nil else { throw Issue.conflict }
            paths[path] = id
            for sid in try strings(row["sessionIds"]) {
                guard assigned[sid] == nil else { throw Issue.conflict }
                assigned[sid] = id
            }
        }
        for id in sourceOrder {
            guard let row = rows[id], let path = row["path"] as? String, path.hasPrefix("/") else { throw Issue.incompatible }
            let destID = paths[path] ?? id
            remap[id] = destID
            let sessions = try strings(row["sessionIds"]).filter { fresh.contains($0) }
            if sessions.isEmpty { continue }
            if paths[path] == nil {
                guard local[destID] == nil else { throw Issue.conflict }
                paths[path] = destID
                order.append(destID)
                var copy = row
                copy["sessionIds"] = [String]()
                local[destID] = copy
            }
            guard var record = local[destID] else { throw Issue.incompatible }
            var ids = try strings(record["sessionIds"])
            for sid in sessions {
                if let owner = assigned[sid] {
                    guard owner == destID else { throw Issue.conflict }
                } else { ids.append(sid); assigned[sid] = destID }
            }
            record["sessionIds"] = ids
            local[destID] = record
        }
        global["workspaceIds"] = order
        for key in ["archivedSessionIds", "pinnedSessionIds"] {
            var ids = try strings(global[key])
            var existing = Set(ids)
            for sid in try strings(fromGlobal[key]) where fresh.contains(sid) && existing.insert(sid).inserted { ids.append(sid) }
            global[key] = ids
        }
        tables["workspaces"] = local
        dest["global"] = global
        dest["tables"] = tables
        let archived = Set(try strings(global["archivedSessionIds"]))
        guard archived.isDisjoint(with: try strings(global["pinnedSessionIds"])) else { throw Issue.conflict }
        return (dest, remap)
    }

    static func merge(primary: Index, donor: Index, from source: URL, into target: URL) throws -> Set<String> {
        let plan = try plan(primary: primary, donor: donor, from: source, into: target)
        if !plan.internalIDs.isEmpty || FileManager.default.fileExists(atPath: target.appendingPathComponent(hiddenFile).path) {
            try Index.write(["sessionIds": plan.internalIDs.sorted()], hiddenFile, to: target)
        }
        if !plan.bots.isEmpty {
            let workspace = target.appendingPathComponent(Index.home + "bot/workspace", isDirectory: true)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        }
        if !plan.state.isEmpty { try Index.write(plan.state, Index.team, to: target) }
        if !plan.known.isEmpty { try Index.write(plan.known, "bot-team.json", to: target) }
        if !plan.spaces.isEmpty { try Index.write(plan.spaces, Index.spaces, to: target) }
        return plan.bots
    }
}
