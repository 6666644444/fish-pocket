import Foundation

/// The pinned history controller returns a contiguous suffix at its cursor.
/// A page may extend that suffix, but never fill it with events from another cut.
struct MiniAppAgentHistory {
    private(set) var events: [JSON]
    private(set) var hasMore: Bool
    private(set) var cursor: Int

    init?(_ snapshot: JSON) {
        guard let raw = snapshot["cursor"].double, let cursor = Int(exactly: raw), cursor >= -1, cursor < Int.max,
              let page = SessionHistoryPage(snapshot, before: cursor + 1, through: cursor),
              Self.isContiguous(page.events, endingAt: cursor),
              page.hasMore == ((page.events.first?["seq"].int ?? 0) > 0) else { return nil }
        self.cursor = cursor
        events = page.events
        hasMore = page.hasMore
    }

    var needsEarlierBoundary: Bool {
        hasMore && events.first?["type"].string != "turn/start"
    }

    mutating func prepend(_ response: JSON) -> Bool {
        guard hasMore, let start = events.first?["seq"].int,
              let page = SessionHistoryPage(response, before: start, through: cursor),
              !page.events.isEmpty, Self.isContiguous(page.events, endingAt: start - 1),
              page.hasMore == ((page.events.first?["seq"].int ?? 0) > 0) else { return false }
        events.insert(contentsOf: page.events, at: 0)
        hasMore = page.hasMore
        return true
    }

    private static func isContiguous(_ events: [JSON], endingAt end: Int) -> Bool {
        let start = end - events.count + 1
        return start >= 0 && events.enumerated().allSatisfy { index, event in
            event["seq"].int == start + index
        } && (!events.isEmpty || end == -1)
    }
}

/// Rebuild reply ownership from durable session events. A queued inbox entry
/// is not admission; DSH appends the user message inside the turn that reads it.
struct MiniAppAgentReply {
    enum Outcome: Equatable {
        case waiting
        case reply(String)
        case unavailable
    }

    let requestID: String
    private var turn: Int?
    private var owned = false
    private var sharedInput = false
    private var text = ""
    private(set) var outcome: Outcome = .waiting

    init(requestID: String) {
        self.requestID = requestID
    }

    mutating func observe(_ event: JSON) {
        guard outcome == .waiting else { return }
        let data = event["data"]
        switch event["type"].string {
        case "turn/start":
            // Without the matching end we cannot release text from this turn.
            if owned { outcome = .unavailable }
            turn = data["turn"].int
            owned = false
            sharedInput = false
            text = ""
        case "user/message":
            guard turn != nil, event["surfaceOp"].string == "append" else { return }
            let source = data["source"]
            if source["kind"].string == "user", source["rpcId"].string == requestID {
                if owned {
                    outcome = .unavailable
                    return
                }
                owned = true
            } else if source["kind"].string != "runtime-context" {
                // Queued inputs can be batched into the same turn, and a
                // person can steer after it starts. Do not disclose that reply.
                sharedInput = true
            }
            if owned && sharedInput { outcome = .unavailable }
        case "step/start":
            // A later step may settle without an assistant message. Its reply
            // cannot be inherited from an earlier step in the same turn.
            if let turn, owned, data["turn"].int == turn { text = "" }
        case "assistant/message":
            guard let turn, owned, data["turn"].int == turn, event["surfaceOp"].string == "append" else { return }
            // Do not return partial text from an interrupted attempt or tool
            // preamble. Some tools conclude the turn without a new answer.
            text = ""
            guard data["interrupted"].bool != true else { return }
            let blocks = data["message"]["content"].array
            guard !blocks.contains(where: { $0["type"].string == "tool-call" }) else { return }
            text = blocks.compactMap { $0["type"].string == "text" ? $0["text"].string : nil }
                .joined().trimmingCharacters(in: .whitespacesAndNewlines)
        case "assistant/attempt":
            guard let turn, owned, data["turn"].int == turn else { return }
            text = ""
        case "turn/end":
            guard let turn, data["turn"].int == turn else { return }
            if owned {
                outcome = !sharedInput && data["reason"]["kind"].string == "completed" && !text.isEmpty
                    ? .reply(text) : .unavailable
            }
            self.turn = nil
        default:
            break
        }
    }
}
