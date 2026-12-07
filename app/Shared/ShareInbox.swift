import Foundation

/// What other apps share to Fish Pocket, on its way from the share extension (app/ShareExtension)
/// to a composer. The extension copies what it was given into a folder of the App Group
/// container, writes where it goes, and opens `fishpocket://share/<id>`; the app takes the folder and
/// puts its text and files in that composer, where they wait to be sent.
///
/// A delivery the link did not bring over (the system would not open the app) is taken the
/// next time the app comes to the front, as long as it is recent.
enum ShareInbox {
    /// Where a delivery goes.
    enum Target: Codable, Hashable {
        /// A new conversation in the current workspace.
        case newConversation
        /// A Bot's own chat, by the Bot's id.
        case bot(String)
        /// A group chat, by the group's id.
        case room(String)
        /// A conversation already there, by its session id (D51).
        case session(String)

        /// Its key in the share sheet's suggestions (`INSendMessageIntent.conversationIdentifier`).
        var conversation: String {
            switch self {
            case .newConversation: "new"
            case .bot(let id): "bot:\(id)"
            case .room(let id): "room:\(id)"
            case .session(let id): "session:\(id)"
            }
        }

        init?(conversation: String) {
            let parts = conversation.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[1].isEmpty else { return nil }
            switch parts[0] {
            case "bot": self = .bot(parts[1])
            case "room": self = .room(parts[1])
            case "session": self = .session(parts[1])
            default: return nil
            }
        }
    }

    struct Delivery: Codable {
        var target: Target
        /// Text and links, one per paragraph.
        var text: String?
        /// File names in the delivery's folder.
        var files: [String]
        var createdAt: Date
    }

    /// A delivery the app took: its folder now belongs to the app, and goes once the composer has the files.
    struct Taken {
        var id: String
        var target: Target
        var text: String?
        var files: [URL]
        var folder: URL
    }

    /// Past this, a delivery that never reached the app is dropped rather than opened unasked.
    static let freshFor: TimeInterval = 30 * 60

    private static let manifest = "delivery.json"
    private static let claimLock = NSLock()

    static func canUseAttachmentName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0") &&
            name.caseInsensitiveCompare(manifest) != .orderedSame
    }

    /// Keep a regular attachment's memory use independent of its size and
    /// refuse a provider file that shrinks or grows during the transfer.
    static func streamAttachment(from source: URL, to target: URL, expectedBytes: Int) throws {
        guard expectedBytes >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try Data().write(to: target, options: .withoutOverwriting)
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: target) } }
        let output = try FileHandle(forWritingTo: target)
        defer { if !complete { try? output.close() } }
        var remaining = expectedBytes
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            guard chunk.count <= remaining else { throw CocoaError(.fileReadCorruptFile) }
            try output.write(contentsOf: chunk)
            remaining -= chunk.count
        }
        guard remaining == 0 else { throw CocoaError(.fileReadCorruptFile) }
        try output.close()
        complete = true
    }

    /// The App Group in use (Shared/AppGroup.swift: Info.plist's `DshAppGroup`, or the one the signature allows).
    static var groupId: String? { AppGroup.id }

    /// `Share/` in the App Group container: `inbox/<id>/` and the targets the app last listed.
    static var root: URL? {
        guard let groupId, let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) else { return nil }
        return container.appending(path: "Share", directoryHint: .isDirectory)
    }

    private static var inbox: URL? { root?.appending(path: "inbox", directoryHint: .isDirectory) }
    private static var staging: URL? { root?.appending(path: "claimed", directoryHint: .isDirectory) }

    // A new app process can recover deliveries nobody acknowledged. This must
    // run once, before either the foreground scan or a deep link claims a share.
    private static let recoverOnLaunch: Void = {
        guard let inbox, let staging else { return }
        recoverClaims(from: staging, into: inbox)
    }()

    // MARK: Extension

    /// A new, empty delivery folder for the extension to copy files into.
    static func newFolder() throws -> (id: String, folder: URL) {
        guard let inbox else { throw CocoaError(.fileNoSuchFile) }
        let id = UUID().uuidString
        let folder = inbox.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (id, folder)
    }

    /// Seal a delivery: written last, so the app never takes a folder still being filled.
    static func seal(_ id: String, delivery: Delivery) throws {
        guard let inbox else { throw CocoaError(.fileNoSuchFile) }
        let data = try JSONEncoder().encode(delivery)
        try data.write(to: inbox.appending(path: "\(id)/\(manifest)"), options: .atomic)
    }

    /// Drop a delivery the extension gave up on.
    static func discard(_ id: String) {
        guard let inbox else { return }
        try? FileManager.default.removeItem(at: inbox.appending(path: id, directoryHint: .isDirectory))
    }

    // MARK: App

    /// Claim a sealed delivery without removing it from persistent storage until
    /// the composer consumes it. Both folders are on the same App Group volume.
    /// nil when it is gone (already taken) or not sealed.
    static func take(_ id: String) -> Taken? {
        _ = recoverOnLaunch
        guard let inbox, let staging else { return nil }
        return take(id, from: inbox, into: staging)
    }

    static func take(_ id: String, from inbox: URL, into staging: URL) -> Taken? {
        guard UUID(uuidString: id) != nil else { return nil }
        return claimLock.withLock { claim(id, from: inbox, into: staging) }
    }

    private static func readDelivery(in folder: URL) -> Delivery? {
        let record = folder.appending(path: manifest)
        guard let folderValues = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              folderValues.isDirectory == true, folderValues.isSymbolicLink == false,
              let recordValues = try? record.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              recordValues.isRegularFile == true, recordValues.isSymbolicLink == false,
              let data = try? Data(contentsOf: record) else { return nil }
        return try? JSONDecoder().decode(Delivery.self, from: data)
    }

    private static func claim(_ id: String, from inbox: URL, into staging: URL) -> Taken? {
        let source = inbox.appending(path: id, directoryHint: .isDirectory)
        guard let delivery = readDelivery(in: source) else { return nil }
        // A second claimant must never clear files already handed to a composer.
        let folder = staging.appending(path: "\(id).\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: source, to: folder)
        } catch {
            return nil
        }
        let files = delivery.files.filter(canUseAttachmentName).map { folder.appending(path: $0) }.filter {
            guard let values = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isSymbolicLink == false && (values.isRegularFile == true || values.isDirectory == true)
        }
        return Taken(id: id, target: delivery.target, text: delivery.text, files: files, folder: folder)
    }

    static func recoverClaims(from staging: URL, into inbox: URL) {
        claimLock.withLock {
            let files = FileManager.default
            guard let folders = try? files.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil),
                  !folders.isEmpty else { return }
            do { try files.createDirectory(at: inbox, withIntermediateDirectories: true) }
            catch { return }
            for folder in folders {
                let parts = folder.lastPathComponent.split(separator: ".", omittingEmptySubsequences: false)
                guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil,
                      UUID(uuidString: String(parts[1])) != nil, readDelivery(in: folder) != nil else { continue }
                // If another delivery has this name, leave both intact. Never
                // replace a pending inbox entry during recovery.
                try? files.moveItem(at: folder, to: inbox.appending(path: String(parts[0]), directoryHint: .isDirectory))
            }
        }
    }

    /// Retain a share whose destination could not be opened. The existing manifest
    /// allows normal foreground delivery to try again.
    static func returnDelivery(_ id: String, from folder: URL) throws {
        guard let inbox else { throw CocoaError(.fileNoSuchFile) }
        try returnDelivery(id, from: folder, into: inbox)
    }

    static func returnDelivery(_ id: String, from folder: URL, into inbox: URL) throws {
        guard UUID(uuidString: id) != nil else { throw CocoaError(.fileNoSuchFile) }
        try claimLock.withLock {
            try FileManager.default.moveItem(at: folder, to: inbox.appending(path: id, directoryHint: .isDirectory))
        }
    }

    /// Sealed deliveries still waiting, newest first; stale ones and folders never sealed are cleared away.
    static func waiting(now: Date = .now) -> [String] {
        _ = recoverOnLaunch
        guard let inbox, let ids = try? FileManager.default.contentsOfDirectory(atPath: inbox.path) else { return [] }
        var fresh: [(String, Date)] = []
        for id in ids {
            guard UUID(uuidString: id) != nil else { continue }
            let folder = inbox.appending(path: id, directoryHint: .isDirectory)
            if let data = try? Data(contentsOf: folder.appending(path: manifest)),
               let delivery = try? JSONDecoder().decode(Delivery.self, from: data) {
                if now.timeIntervalSince(delivery.createdAt) < freshFor { fresh.append((id, delivery.createdAt)); continue }
            } else if let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate,
                      now.timeIntervalSince(created) < freshFor {
                // Still being filled by the extension.
                continue
            }
            try? FileManager.default.removeItem(at: folder)
        }
        return fresh.sorted { $0.1 > $1.1 }.map(\.0)
    }
}

/// The Bots, group chats and recent conversations the share extension offers, as the app last
/// listed them: written by the app (`ShareTargetsWriter`), each Bot and group with its avatar
/// drawn into `avatars/` next to it. Only names, pictures and conversation titles go here, no
/// messages.
struct ShareTargets: Codable, Equatable {
    struct Bot: Codable, Equatable, Identifiable {
        var id: String
        var name: String
        var role: String
    }

    struct Room: Codable, Equatable, Identifiable {
        var id: String
        var name: String
        var memberCount: Int
    }

    /// A conversation of this phone, as the session list names it (D51).
    struct Session: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        /// Its workspace's name, nil for one in none.
        var workspace: String?
    }

    /// A Bot or a group, as one list.
    enum Entry: Identifiable {
        case bot(Bot), room(Room)

        var id: String {
            switch self {
            case .bot(let bot): "bot:\(bot.id)"
            case .room(let room): "room:\(room.id)"
            }
        }
    }

    var bots: [Bot]
    var rooms: [Room]
    /// The Bots and groups in one order, the Bot page's (`bot:<id>`, `room:<id>`).
    var order: [String]
    /// The most recently updated conversations, newest first (not the Bots' or the groups').
    var sessions: [Session]

    init(bots: [Bot], rooms: [Room], order: [String] = [], sessions: [Session] = []) {
        self.bots = bots
        self.rooms = rooms
        self.order = order
        self.sessions = sessions
    }

    /// A file an older app wrote has no groups, no order or no conversations.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bots = try container.decode([Bot].self, forKey: .bots)
        rooms = try container.decodeIfPresent([Room].self, forKey: .rooms) ?? []
        order = try container.decodeIfPresent([String].self, forKey: .order) ?? []
        sessions = try container.decodeIfPresent([Session].self, forKey: .sessions) ?? []
    }

    /// The Bots and groups as one list, in the Bot page's order. Without one (a file an older
    /// app wrote), the Bots, then the groups.
    var entries: [Entry] {
        let all = bots.map(Entry.bot) + rooms.map(Entry.room)
        guard !order.isEmpty else { return all }
        let byId = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return order.compactMap { byId[$0] }
    }

    static let empty = ShareTargets(bots: [], rooms: [])

    private static var fileURL: URL? { ShareInbox.root?.appending(path: "targets.json") }
    static var avatarFolder: URL? { ShareInbox.root?.appending(path: "avatars", directoryHint: .isDirectory) }

    static func avatarURL(of id: String) -> URL? { avatar(named: "bot-\(id)") }
    static func avatarURL(ofRoom id: String, dark: Bool) -> URL? { avatar(named: "room-\(id)\(dark ? "-dark" : "")") }

    private static func avatar(named name: String) -> URL? {
        avatarFolder?.appending(path: "\(name.replacingOccurrences(of: "/", with: "_")).png")
    }

    static func read() -> ShareTargets {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let targets = try? JSONDecoder().decode(ShareTargets.self, from: data) else { return .empty }
        return targets
    }

    func write() {
        guard let fileURL = Self.fileURL, let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
