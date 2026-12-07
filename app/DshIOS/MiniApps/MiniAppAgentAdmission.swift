import Foundation

/// Native admission shared by future SDK entry points. The caller supplies a
/// grant check bound to its page and publication, never page-supplied authority.
@MainActor
struct MiniAppAgentAdmission {
    struct Refused: Error {}

    let app: MiniApp
    let registry: MiniAppSessionRegistry
    let currentEngine: () -> AppModel?
    let checkPageGrant: () throws -> Void

    struct Target {
        fileprivate let engine: AppModel
        fileprivate let installation: UUID
        fileprivate let workspaceID: String
        let sessionID: String
    }

    func prepare(continuing sessionID: String?) async throws -> Target {
        try Task.checkCancellation()
        try checkPageGrant()
        guard let engine = currentEngine(), engine.connected else { throw Refused() }

        if let sessionID {
            // A missing continuation is an error. In particular, do not create
            // a blank session or a workspace as a side effect of a denied ID.
            guard let workspace = engine.workspaces.first(where: { $0.path == MiniAppStore.enginePath && $0.sessionIds.contains(sessionID) }),
                  let installation = try registry.currentInstallation(app) else {
                throw Refused()
            }
            let target = Target(engine: engine, installation: installation, workspaceID: workspace.id, sessionID: sessionID)
            try validate(target)
            return target
        }

        guard let installation = try registry.begin(app) else { throw Refused() }

        let workspaceID: String
        if let existing = engine.workspaces.first(where: { $0.path == MiniAppStore.enginePath }) {
            workspaceID = existing.id
        } else {
            let result = try await engine.client.call("workspace/create", ["request": ["path": .string(MiniAppStore.enginePath)]])
            try validate(engine, installation: installation)
            guard let id = result["workspace"]["workspaceId"].string, !id.isEmpty,
                  result["workspace"]["path"].string == MiniAppStore.enginePath else { throw Refused() }
            workspaceID = id
        }
        // Omitting sessionId tells DSH to mint one, rather than claim a blank conversation.
        let result = try await engine.client.call("session/create", ["request": ["workspaceId": .string(workspaceID)]])
        try validate(engine, installation: installation)
        guard let id = result["sessionId"].string, !id.isEmpty else { throw Refused() }
        // Creation and workspace membership arrive over different transports.
        let deadline = ContinuousClock.now + .seconds(5)
        while liveWorkspace(workspaceID, sessionID: id, engine: engine) == nil {
            guard ContinuousClock.now < deadline else { throw Refused() }
            try await Task.sleep(for: .milliseconds(100))
            try validate(engine, installation: installation)
        }
        guard try registry.record(id, app: app, workspaceID: workspaceID, installation: installation) else { throw Refused() }
        engine.notePlaceholder(id, cwd: MiniAppStore.enginePath)
        let target = Target(engine: engine, installation: installation, workspaceID: workspaceID, sessionID: id)
        try validate(target)
        return target
    }

    func dispatch(_ target: Target, content: [JSON], requestID: String) async throws {
        try validate(target)
        let model = SessionModel(sessionId: target.sessionID, app: target.engine)
        try await model.prompt(content: content, steer: false, requestId: requestID) { try validate(target) }
    }

    /// Consume only the admitted session's durable stream. When it drops,
    /// reconstruct from a snapshot instead of mixing halves of two transcripts.
    func reply(_ target: Target, requestID: String) async throws -> String {
        let reply = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await observeReply(target, requestID: requestID) }
            group.addTask {
                let deadline = ContinuousClock.now + .seconds(300)
                // Navigation and explicit revoke cancel the caller directly.
                // Publication/installation changes may have no event on this stream.
                while ContinuousClock.now < deadline {
                    try await Task.sleep(for: .seconds(1))
                    try await validate(target)
                }
                throw Refused()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw Refused() }
            return first
        }
        try validate(target)
        return reply
    }

    private func observeReply(_ target: Target, requestID: String) async throws -> String {
        try validate(target)
        let args: JSON = ["request": [
            "address": ["kind": "session", "sessionId": .string(target.sessionID)],
            "maxMessages": 160,
            "turnWindow": ["minMessages": 24, "minTurns": 2],
        ]]
        while !Task.isCancelled {
            var reply = MiniAppAgentReply(requestID: requestID)
            var cursor: Int?
            do {
                let stream = target.engine.mux.openScoped("session/follow", args)
                defer { stream.cancel() }
                for try await frame in stream.items {
                    try Task.checkCancellation()
                    switch frame["type"].string {
                    case "snapshot":
                        try validate(target)
                        guard var history = MiniAppAgentHistory(frame) else { throw Refused() }
                        // A long turn can push its opening out of the follow page.
                        // Find that boundary from the same immutable log cut.
                        for _ in 0..<2 where history.needsEarlierBoundary {
                            try validate(target)
                            guard let start = history.events.first?["seq"].int else { throw Refused() }
                            let page = try await target.engine.client.call("session/page", ["request": [
                                "address": args["request"]["address"],
                                "throughSeq": .number(Double(history.cursor)),
                                "beforeSeq": .number(Double(start)),
                                "maxMessages": 160,
                                "turnWindow": ["minMessages": 1, "minTurns": 1],
                            ]])
                            try validate(target)
                            guard history.prepend(page) else { throw Refused() }
                        }
                        reply = MiniAppAgentReply(requestID: requestID)
                        cursor = history.cursor
                        for event in history.events { reply.observe(event) }
                    case "event":
                        let event = frame["event"]
                        guard let last = cursor, last < Int.max, let raw = event["seq"].double,
                              let seq = Int(exactly: raw), seq == last + 1 else { throw Refused() }
                        cursor = seq
                        reply.observe(event)
                    default: continue
                    }
                    switch reply.outcome {
                    case .waiting: continue
                    case .unavailable: throw Refused()
                    case .reply(let text):
                        try validate(target)
                        return text
                    }
                }
            } catch is URLError {
                // Retry transport failures, never engine errors or denied grants.
            }
            try await Task.sleep(for: .seconds(1))
            try validate(target)
        }
        throw CancellationError()
    }

    func validate(_ target: Target) throws {
        try Task.checkCancellation()
        try checkPageGrant()
        try validateOwnership(target)
    }

    /// Used after the authorized page deliberately dismisses itself to open a chat.
    func validateOwnership(_ target: Target) throws {
        guard currentEngine() === target.engine, target.engine.connected,
              let workspace = liveWorkspace(target.workspaceID, sessionID: target.sessionID, engine: target.engine),
              !target.engine.isArchived(target.sessionID),
              try registry.permits(target.sessionID, app: app, workspaceID: workspace.id,
                                   liveSessions: [target.sessionID], installation: target.installation) else {
            throw Refused()
        }
    }

    func sessions() throws -> JSON {
        try Task.checkCancellation()
        try checkPageGrant()
        guard let engine = currentEngine(), engine.connected else { throw Refused() }
        var ids = Set<String>()
        for workspace in engine.workspaces where workspace.path == MiniAppStore.enginePath {
            ids.formUnion(try registry.ownedSessions(app: app, workspaceID: workspace.id, liveSessions: Set(workspace.sessionIds)))
        }
        let sorted = ids.compactMap { engine.sessions[$0] }.filter { !engine.isArchived($0.id) }.sorted {
            $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt
        }
        return .array(sorted.map { summary in
            ["session": .string(summary.id), "title": .string(engine.title(of: summary.id)),
             "updatedAt": .number((summary.updatedAt.timeIntervalSince1970 * 1000).rounded()), "running": .bool(summary.running)]
        })
    }

    private func liveWorkspace(_ workspaceID: String, sessionID: String, engine: AppModel) -> Workspace? {
        engine.workspaces.first { $0.id == workspaceID && $0.path == MiniAppStore.enginePath && $0.sessionIds.contains(sessionID) }
    }

    private func validate(_ engine: AppModel, installation: UUID) throws {
        try Task.checkCancellation()
        try checkPageGrant()
        try validateEngine(engine, installation: installation)
    }

    private func validateEngine(_ engine: AppModel, installation: UUID) throws {
        guard currentEngine() === engine, engine.connected,
              try registry.isCurrent(app, installation: installation) else { throw Refused() }
    }
}
