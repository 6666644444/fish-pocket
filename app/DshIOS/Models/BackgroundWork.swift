import Foundation

/// A conversation with an agent at work in it, as the 待办 tab lists it: one row per place the
/// user would open (a conversation, a Bot's chat, a group), however many of its sessions run.
struct RunningWork: Identifiable, Hashable {
    enum Place: Hashable {
        case session(String)
        case bot(String)
        case room(String)
    }

    let place: Place
    let title: String
    /// Subagents at work under it (a group's members count here too).
    let helpers: Int
    let updatedAt: Date
    var id: Place { place }
}

/// A switched-on chat-app connection (Bot settings → 聊天软件, ds-bot's IM bridge): the bridge
/// runs in this engine, so the Bot hears that app's messages only while the app runs.
struct ChatAppLink: Identifiable, Hashable {
    let id: String
    /// The chat app's name (微信, Telegram …).
    let app: String
    /// The Bot it hands the messages to.
    let bot: String?
}

/// What the 待办 tab shows and what keeps the app running off screen: the two read the same
/// lists, so the page says exactly why the app is (or is not) kept alive. Only work that needs
/// this phone's engine counts: a session on a computer goes on without the phone.
extension AppModel {
    /// This engine's running sessions, folded into the place each belongs to.
    var runningWork: [RunningWork] {
        let running = sessions.values.filter(\.running)
        guard !running.isEmpty else { return [] }
        let team = botTeam
        let bots = team.bots, rooms = team.rooms
        var found: [RunningWork.Place: (helpers: Int, updatedAt: Date)] = [:]
        for session in running {
            let root = rootSession(of: session.id)
            let place: RunningWork.Place
            // The place's own session is not a helper; a subagent, or a group's member, is.
            let own: Bool
            if let bot = bots.first(where: { $0.sessionId == root || $0.parts.contains(root) }) {
                place = .bot(bot.id)
                own = session.id == root
            } else if let room = rooms.first(where: { $0.sessionId == root || $0.sessions.contains(root) }) {
                place = .room(room.id)
                own = session.id == room.sessionId
            } else {
                place = .session(root)
                own = session.id == root
            }
            let updatedAt = sessions[root]?.updatedAt ?? session.updatedAt
            let known = found[place]
            found[place] = ((known?.helpers ?? 0) + (own ? 0 : 1), max(known?.updatedAt ?? updatedAt, updatedAt))
        }
        return found.map { place, entry in
            let title = switch place {
            case .session(let id): self.title(of: id)
            case .bot(let id): team.bot(id)?.name ?? "Bot"
            case .room(let id): team.room(id)?.name ?? String(localized: "群聊")
            }
            return RunningWork(place: place, title: title, helpers: entry.helpers, updatedAt: entry.updatedAt)
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Switched-on automations, the next to run first: each needs the engine at its time.
    var armedSchedules: [JSON] {
        scheduleCatalog.filter(ScheduleRule.isArmed).sorted { ($0["scheduledAt"].string ?? "~") < ($1["scheduledAt"].string ?? "~") }
    }

    /// Switched-on chat-app connections, in the Bot settings' order.
    var chatAppLinks: [ChatAppLink] {
        let team = botTeam
        return team.team["im"]["connections"].array
            .filter { $0["enabled"].bool ?? true }
            .map { ChatAppLink(id: $0["id"].string ?? "", app: IMPlatform.name($0["platform"].string), bot: $0["botId"].string.flatMap(team.bot)?.name) }
    }

    /// Something on the 待办 tab needs the engine to keep running while the app is away.
    var keepsAppAlive: Bool {
        sessions.values.contains(where: \.running) || !liveJobs.isEmpty || scheduleCatalog.contains(where: ScheduleRule.isArmed)
            || !chatAppLinks.isEmpty
    }

    /// Beside the 保持运行 switch while chat apps are connected: what the switch means for them.
    func chatAppsNote(keepingAlive: Bool) -> String? {
        guard let names = chatAppNames else { return nil }
        return keepingAlive
            ? String(localized: "已连接\(names)：离开 App 后也会保持运行，收得到消息。")
            : String(localized: "已连接\(names)：离开 App 后可能收不到消息。")
    }

    /// Added to the question before the switch goes off, while chat apps are connected.
    var chatAppsOffWarning: String? {
        chatAppNames.map { String(localized: "你连接的\($0)可能会收不到消息。") }
    }

    /// The connected chat apps' names, each once ("微信和 Telegram"); nil when there is none.
    private var chatAppNames: String? {
        var seen: Set<String> = []
        let names = chatAppLinks.map(\.app).filter { seen.insert($0).inserted }
        return names.isEmpty ? nil : names.formatted(.list(type: .and))
    }

    /// A subagent's top session (subagents can nest).
    private func rootSession(of id: String) -> String {
        var current = id
        var seen: Set<String> = []
        while let session = sessions[current], session.isSubagent, let parent = session.parentId, seen.insert(current).inserted {
            current = parent
        }
        return current
    }
}
