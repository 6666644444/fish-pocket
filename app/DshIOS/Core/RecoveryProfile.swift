import Foundation

/// The same iPhone can switch repeatedly between unrelated histories. Keep
/// the device's Bot choices with their directory, not with the last launch.
/// An imported ZIP can never supply a namespace for local UserDefaults.
struct RecoveryProfile: Codable, Sendable {
    static let filename = "fish-restore-profile.json"
    let id: UUID
    let moods: [String: String]
    static let live: Self? = {
        guard MigrationStore.boot != .blocked else { return nil }
        return read(MigrationStore.live.data)
    }()

    func key(_ base: String) -> String { base + "." + id.uuidString }
    static func localKey(_ base: String) -> String { live?.key(base) ?? base }

    static func read(_ root: URL) -> Self? {
        let file = root.appendingPathComponent(filename)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue < 256 * 1024,
              let bytes = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: bytes)
    }

    func save(_ root: URL) throws {
        let data = try JSONEncoder().encode(self)
        guard data.count < 256 * 1024 else { throw FishArchive.Failure.limit }
        try data.write(to: root.appendingPathComponent(Self.filename), options: [.withoutOverwriting])
    }

    /// Only explicit session bindings in the selected primary can establish
    /// continuity. Names, group members, tasks and workspace scopes never do.
    static func inferredMoods(_ root: URL) -> [String: String] {
        typealias Object = MigrationChats.Object
        guard let config = try? MigrationChats.object(root, MigrationChats.home + "feiyu-mood/config.json"),
              config["模式"] as? String != "workspace", let slots = config["slots"] as? [Object],
              slots.count <= 128,
              let team = try? MigrationChats.object(root, MigrationChats.team),
              let bots = team["bots"] as? [String: Object] else { return [:] }
        func key(_ id: String) -> String { id.hasPrefix("session-") ? String(id.dropFirst(8)) : id }
        var index = [String: Set<String>]()
        for (id, item) in bots where MigrationChats.identifier(id) && (item["id"] as? String ?? id) == id {
            var sessions = [id]
            if let current = item["sessionId"] as? String { sessions.append(current) }
            for part in item["segments"] as? [Any] ?? [] {
                if let sid = (part as? String) ?? (part as? Object)?["sessionId"] as? String { sessions.append(sid) }
            }
            for sid in sessions where MigrationChats.identifier(sid) {
                index[key(sid), default: []].insert(id)
            }
        }
        var candidates = [String: String](), seen = Set<String>(), duplicate = Set<String>()
        for slot in slots {
            guard let slotID = slot["id"] as? String, MigrationChats.identifier(slotID),
                  seen.insert(slotID).inserted else { return [:] }
            guard let sessions = slot["sessions"] as? [String], !sessions.isEmpty else { continue }
            let ids = sessions.compactMap { sid -> String? in
                guard let ids = index[key(sid)], ids.count == 1 else { return nil }
                return ids.first
            }
            guard let bot = ids.first, ids.count == sessions.count, ids.allSatisfy({ $0 == bot }) else { continue }
            if candidates.updateValue(slotID, forKey: bot) != nil { duplicate.insert(bot) }
        }
        var result = [String: String]()
        for (bot, slot) in candidates where !duplicate.contains(bot) { result[slot] = bot }
        return result
    }
}
