import Foundation

/// Only a live start followed by a live success in the same generation can
/// qualify. Replayed projections and repeated end frames cannot mint a ticket.
struct TurnBanner {
    static let hasIsland = Bundle.main.builtInPlugInsURL.flatMap {
        try? FileManager.default.contentsOfDirectory(atPath: $0.path)
    }?.contains { $0.hasPrefix("DshLiveActivity") && $0.hasSuffix(".appex") } ?? false

    private var latest = [String: Int]()
    private var started = [String: Int]()
    private(set) var pending = [String: Int]()

    mutating func observe(_ id: String, _ outcome: TurnOutcome?, live: Bool, background: Bool) {
        guard live, let outcome else {
            started[id] = nil
            pending[id] = nil
            return
        }
        let n = outcome.turn
        guard n >= (latest[id] ?? 0) else { return }
        if latest[id] != n {
            latest[id] = n
            started[id] = outcome.phase == .running ? n : nil
            pending[id] = nil
        }
        guard outcome.phase != .running, started.removeValue(forKey: id) == n else { return }
        if background && outcome.phase == .completed { pending[id] = n }
    }

    mutating func foreground() { pending.removeAll() }

    mutating func take(_ id: String, active: Bool, systemPending: Bool, systemHandled: Bool,
                       eligible: Bool, hasIsland: Bool) -> Int? {
        guard !active, !systemPending, let n = pending.removeValue(forKey: id),
              eligible, !hasIsland, !systemHandled else { return nil }
        return n
    }
}
