import Foundation

/// The engine's transient stream and the durable event cursor are different
/// sequences. A replacement baseline is authoritative and never synthesizes
/// speech, usage samples, alerts or a durable assistant row.
struct StreamRecovery {
    enum Change: Equatable { case none, start, end, changed, text(String) }
    struct Partial {
        let kind: String
        var text = ""
        var toolId: String?
        var toolName: String?
        var cardPending = false
        private(set) var arguments: JSON = .null
        private(set) var readyToDecode = false
        var decodable: String? { readyToDecode ? text : nil }

        /// Tool parameters are JSON objects. Don't allocate and try decoding
        /// a growing prefix on every redraw, or decode a finished tool again
        /// as the other blocks keep streaming. Keep the original text intact.
        mutating func decodeIfNeeded() {
            guard let decodable else { return }
            arguments = (try? JSONDecoder().decode(JSON.self, from: Data(decodable.utf8))) ?? .null
            readyToDecode = false
        }

        mutating func appendTool(_ chunk: JSON, privateChat: @autoclosure () -> Bool) -> Bool {
            let oldId = toolId, oldName = toolName
            toolId = chunk["id"].string ?? toolId
            toolName = chunk["name"].string ?? toolName
            if oldName != toolName { cardPending = toolName == "show_view" && privateChat() }
            // A private card is presented only by its durable receipt. Don't
            // even join the arguments in a packed show_view reconnect run.
            if cardPending {
                text = ""
                readyToDecode = false
                arguments = .null
                return oldName != toolName || oldId != toolId
            }
            if let delta = chunk["argumentsDelta"].string { appendArguments(delta) }
            else { for value in chunk["args"].array { appendArguments(value.string ?? "") } }
            return true
        }

        private mutating func appendArguments(_ delta: String) {
            text += delta
            guard let last = delta.utf8.last(where: { $0 > 32 }) else { return }
            arguments = .null
            readyToDecode = last == 125 || last == 93 // } or ]
        }
    }

    mutating func prepareArguments() {
        let pending = partials.compactMap { $0.value.readyToDecode ? $0.key : nil }
        for index in pending { partials[index]?.decodeIfNeeded() }
    }

    private(set) var id: String?
    private(set) var turn: Int?
    private(set) var step: Int?
    private(set) var partials = [Int: Partial]()
    private var next = 0
    private var revision: Int?

    private mutating func open(_ attempt: JSON) -> Bool {
        guard let current = attempt["attemptId"].string, !current.isEmpty else { return false }
        id = current
        turn = attempt["turn"].int
        step = attempt["step"].int
        return true
    }

    mutating func restore(_ baseline: JSON, cursor: Int, privateChat: Bool) -> Bool {
        self = Self()
        let attempt = baseline["activeAttempt"]
        if let start = attempt["startedAfterSeq"].int, start > cursor { return false }
        guard open(attempt) else { return false }
        revision = baseline["revision"].int
        let expected = attempt["nextIndex"].int
        for run in attempt["stream"].array {
            if run["type"].string == "chunk" {
                _ = append(run["chunk"], privateChat: privateChat)
                next += 1
                continue
            }
            guard let index = run["index"].int, index >= 0 else { self = Self(); return false }
            switch run["type"].string {
            case "text-chunks", "reasoning-chunks":
                let kind = run["type"].string == "text-chunks" ? "text" : "reasoning"
                let texts = run["texts"].array
                guard partials[index] == nil || partials[index]?.kind == kind else { self = Self(); return false }
                partials[index, default: Partial(kind: kind)].text += texts.compactMap(\.string).joined()
                next += texts.count
            case "tool-call-chunks":
                guard partials[index] == nil || partials[index]?.kind == "tool" else { self = Self(); return false }
                _ = partials[index, default: Partial(kind: "tool")].appendTool(run, privateChat: privateChat)
                next += run["args"].array.count
            default: self = Self(); return false
            }
        }
        if let expected, next != expected { self = Self(); return false }
        return true
    }

    mutating func accept(_ frame: JSON, privateChat: @autoclosure () -> Bool) -> Change {
        guard let incoming = frame["attemptId"].string, !incoming.isEmpty else { return .none }
        let version = frame["revision"].int
        if frame["type"].string == "start" {
            if let version, let revision, version <= revision, version != 1 || incoming == id { return .none }
            self = Self()
            _ = open(frame)
            revision = version
            return .start
        }
        guard id == incoming else { return .none }
        if let version, let revision, version <= revision { return .none }
        switch frame["type"].string {
        case "chunk":
            if let position = frame["index"].int {
                if position < next { return .none }
                // Leave a gap to the next snapshot or durable record. Never
                // splice a suffix onto a prefix that is missing chunks.
                guard position == next else { self = Self(); return .end }
            }
            revision = version ?? revision
            next += 1
            return append(frame["chunk"], privateChat: privateChat())
        case "end": self = Self(); return .end
        default: return .none
        }
    }

    private mutating func append(_ chunk: JSON, privateChat: @autoclosure () -> Bool) -> Change {
        let index = chunk["index"].int ?? 0
        guard index >= 0 else { return .none }
        switch chunk["type"].string {
        case "text-delta", "reasoning-delta":
            let kind = chunk["type"].string == "text-delta" ? "text" : "reasoning"
            guard let text = chunk["text"].string, !text.isEmpty,
                  partials[index] == nil || partials[index]?.kind == kind else { return .none }
            partials[index, default: Partial(kind: kind)].text += text
            return kind == "text" ? .text(text) : .changed
        case "tool-call-delta":
            guard partials[index] == nil || partials[index]?.kind == "tool" else { return .none }
            let changed = partials[index, default: Partial(kind: "tool")].appendTool(chunk, privateChat: privateChat())
            return changed ? .changed : .none
        default: return .none
        }
    }
}
