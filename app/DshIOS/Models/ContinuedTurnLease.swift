struct TurnOutcome: Equatable {
    enum Phase: String { case running, completed, cancelled, failed }
    let turn: Int
    let phase: Phase

    init?(_ value: JSON?) {
        guard let value, let rawTurn = value["turn"].double, let turn = Int(exactly: rawTurn), turn > 0,
              let phase = value["phase"].string.flatMap(Phase.init(rawValue:)) else { return nil }
        self.turn = turn
        self.phase = phase
    }
}

/// Whether every session covered by this OS request has a matching, durable end.
/// A session seen running without a turn number keeps the result unknown until
/// its start arrives; an old completion can never supply that missing start.
struct ContinuedTurnLease {
    private struct Entry {
        var turn: Int?
        var phase: TurnOutcome.Phase?
    }

    private var entries: [String: Entry] = [:]
    private var previousTurns = 0
    private var previousCompletions = 0
    private var hadFailure = false
    private var missedEnd = false

    init(running: Set<String> = [], outcomes: [String: TurnOutcome] = [:]) {
        for session in running { observe(session: session, outcome: outcomes[session], isRunning: true) }
    }

    mutating func observe(session: String, outcome: TurnOutcome?, isRunning: Bool, liveStart: Bool = false) {
        // A control-stream start may arrive before the separate status frame.
        // Replay/baseline values can only enroll sessions known to be running.
        if entries[session] == nil, isRunning || liveStart { entries[session] = Entry() }
        guard var entry = entries[session], let outcome else { return }
        if outcome.phase == .running {
            guard isRunning || liveStart, entry.turn.map({ outcome.turn > $0 }) ?? true else { return }
            if entry.turn != nil {
                previousTurns += 1
                if entry.phase == .completed { previousCompletions += 1 }
                if entry.phase == .running { missedEnd = true }
            }
            entry = Entry(turn: outcome.turn, phase: .running)
        } else {
            guard outcome.turn == entry.turn, entry.phase == .running else { return }
            entry.phase = outcome.phase
            if outcome.phase != .completed { hadFailure = true }
        }
        entries[session] = entry
    }

    var count: Int { previousTurns + entries.count }
    var completed: Int { previousCompletions + entries.values.filter { $0.phase == .completed }.count }
    var completedTurns: [String: Int] {
        entries.compactMapValues { $0.phase == .completed ? $0.turn : nil }
    }

    mutating func markEvidenceInterrupted() { missedEnd = true }

    var success: Bool? {
        if hadFailure { return false }
        guard !missedEnd, !entries.isEmpty, completed == count else { return nil }
        return true
    }
}
