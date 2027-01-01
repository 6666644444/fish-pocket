import Foundation

/// The marker lives outside the imported tree. Installation is synchronous and
/// process-once, before the virtual root is installed. No ZIP or SQLite work on launch.
struct MigrationStore {
    let data: URL
    private var parent: URL { data.deletingLastPathComponent() }
    var backup: URL { parent.appendingPathComponent("dsh-ios.before-restore", isDirectory: true) }
    var safetyZip: URL { parent.appendingPathComponent("Fish-before-restore.zip") }
    func preview(_ id: UUID) -> URL { parent.appendingPathComponent("dsh-ios.preview-" + id.uuidString, isDirectory: true) }
    var marker: URL { parent.appendingPathComponent("dsh-ios.restore.json") }
    func staging(_ id: UUID) -> URL { parent.appendingPathComponent("dsh-ios.pending-" + id.uuidString, isDirectory: true) }
    private func previous(_ id: UUID) -> URL { parent.appendingPathComponent("dsh-ios.previous-" + id.uuidString, isDirectory: true) }
    private var fm: FileManager { .default }

    private struct Intent: Codable {
        let id: UUID
        let original: UInt64
        let staged: UInt64
        let previous: UInt64?
        var undo: Bool? = nil // Missing in markers written by older builds.
    }

    enum Outcome { case normal, restored, rolledBack, blocked }
    static let live = MigrationStore(data: EnginePaths.data)
    static let boot: Outcome = {
        let outcome = live.coldStart()
        // A force quit before writing the marker can strand a partial extraction.
        // Capture names before admitting any new import and unlink off the main thread.
        if outcome != .blocked, let leaves = try? live.fm.contentsOfDirectory(atPath: live.parent.path) {
            for prefix in ["dsh-ios.pending-", "dsh-ios.preview-"] {
                for leaf in leaves where leaf.hasPrefix(prefix) {
                    if let id = UUID(uuidString: String(leaf.dropFirst(prefix.count))), leaf == prefix + id.uuidString {
                        live.discard(live.parent.appendingPathComponent(leaf))
                    }
                }
            }
        }
        return outcome
    }()

    private func directoryID(_ url: URL) throws -> UInt64? {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try fm.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let id = attributes[.systemFileNumber] as? NSNumber else { throw FishArchive.Failure.invalid }
        return id.uint64Value
    }

    /// Caller has already extracted, checked the databases and rechecked idleness.
    func schedule(_ id: UUID) throws {
        guard !fm.fileExists(atPath: marker.path), let old = try directoryID(data),
              let staged = try directoryID(staging(id)),
              try directoryID(staging(id).appendingPathComponent(FishArchive.home)) != nil
        else { throw FishArchive.Failure.invalid }
        let intent = Intent(id: id, original: old, staged: staged, previous: try directoryID(backup))
        try JSONEncoder().encode(intent).write(to: marker, options: .atomic)
    }

    var canUndo: Bool {
        !fm.fileExists(atPath: marker.path) && (try? directoryID(backup)) != nil &&
            (try? directoryID(backup.appendingPathComponent(FishArchive.home))) != nil
    }

    /// Only the intent is written while the engine is alive. The old directory
    /// stays in place until the next boot. Undo is itself reversible.
    @discardableResult func scheduleUndo() throws -> UUID {
        guard canUndo, let original = try directoryID(data), let other = try directoryID(backup),
              original != other else { throw FishArchive.Failure.invalid }
        let plan = Intent(id: UUID(), original: original, staged: other, previous: nil, undo: true)
        try JSONEncoder().encode(plan).write(to: marker, options: .atomic)
        return plan.id
    }

    func cancel(_ id: UUID) throws {
        let plan = try JSONDecoder().decode(Intent.self, from: Data(contentsOf: marker))
        guard id == plan.id, try directoryID(data) == plan.original else { throw FishArchive.Failure.invalid }
        if plan.undo == true {
            guard try directoryID(backup) == plan.staged else { throw FishArchive.Failure.invalid }
        } else {
            guard try directoryID(staging(id)) == plan.staged,
                  try directoryID(backup) == plan.previous else { throw FishArchive.Failure.invalid }
        }
        try fm.removeItem(at: marker)
        if plan.undo != true { discard(staging(id)) }
    }

    /// Both a failed move and a process death between moves follow this path.
    /// An unrecognized directory is never overwritten, even if the marker is stale.
    private func rollback(_ plan: Intent) throws {
        let stage = staging(plan.id), prior = previous(plan.id)
        if try directoryID(data) == plan.staged {
            guard try directoryID(backup) == plan.original, try directoryID(stage) == nil else { throw FishArchive.Failure.invalid }
            try fm.moveItem(at: data, to: stage)
        }
        if try directoryID(data) == nil {
            guard try directoryID(backup) == plan.original else { throw FishArchive.Failure.invalid }
            try fm.moveItem(at: backup, to: data)
        }
        guard try directoryID(data) == plan.original else { throw FishArchive.Failure.invalid }
        if let earlier = plan.previous, try directoryID(prior) == earlier {
            guard try directoryID(backup) == nil else { throw FishArchive.Failure.invalid }
            try fm.moveItem(at: prior, to: backup)
        }
        if plan.undo == true {
            // On a crash the saved copy may still be in its original location.
            if try directoryID(stage) == plan.staged {
                guard try directoryID(backup) == nil else { throw FishArchive.Failure.invalid }
                try fm.moveItem(at: stage, to: backup)
            }
            guard try directoryID(backup) == plan.staged else { throw FishArchive.Failure.invalid }
        }
        try fm.removeItem(at: marker)
        if plan.undo != true, try directoryID(stage) == plan.staged { discard(stage) }
    }

    private func discard(_ url: URL) {
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: url) }
    }

    func coldStart(afterMove: (Int) throws -> Void = { _ in }) -> Outcome {
        let raw: Data
        do { raw = try Data(contentsOf: marker) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return .normal }
        catch { return .blocked }
        guard let plan = try? JSONDecoder().decode(Intent.self, from: raw) else { return .blocked }
        let stage = staging(plan.id), prior = previous(plan.id)
        do {
            if plan.undo == true {
                guard plan.previous == nil, try directoryID(data) == plan.original,
                      try directoryID(backup) == plan.staged, try directoryID(stage) == nil,
                      try directoryID(backup.appendingPathComponent(FishArchive.home)) != nil else {
                    throw FishArchive.Failure.invalid
                }
                try fm.moveItem(at: backup, to: stage)
                try afterMove(3)
            }
            guard try directoryID(data) == plan.original, try directoryID(backup) == plan.previous,
                  try directoryID(stage) == plan.staged, try directoryID(prior) == nil,
                  try directoryID(stage.appendingPathComponent(FishArchive.home)) != nil
            else { throw FishArchive.Failure.invalid }
            if plan.previous != nil { try fm.moveItem(at: backup, to: prior) }
            try fm.moveItem(at: data, to: backup)
            try afterMove(1)
            try fm.moveItem(at: stage, to: data)
            try afterMove(2)
            try fm.removeItem(at: marker)
            if plan.previous != nil { discard(prior) }
            return .restored
        } catch {
            do { try rollback(plan); return .rolledBack }
            catch { return .blocked }
        }
    }
}
