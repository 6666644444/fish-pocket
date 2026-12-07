import Foundation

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
                owned = true
            } else if source["kind"].string != "runtime-context" {
                // Queued inputs can be batched into the same turn, and a
                // person can steer after it starts. Do not disclose that reply.
                sharedInput = true
            }
            if owned && sharedInput { outcome = .unavailable }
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
