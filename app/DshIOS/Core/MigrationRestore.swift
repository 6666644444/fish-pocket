import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A preview owns two validated, private snapshots. The file provider is
/// consulted once only. All expensive work finishes before the boot marker.
struct MigrationRestore: Identifiable, Sendable {
    enum Mode: String, Sendable { case deviceFirst, backupFirst, replace }
    enum Issue: Error { case changed, incompatible, conflict, localSnapshot }
    let id: UUID
    let sourceModified: Date?
    let current: MigrationChats.Summary
    let incoming: MigrationChats.Summary
    let commonSessions: Int
    let commonBots: Int
    let canKeepDevice: Bool
    let canKeepBackup: Bool
    var canMerge: Bool { canKeepDevice || canKeepBackup }
    func supports(_ mode: Mode) -> Bool {
        switch mode {
        case .deviceFirst: return canKeepDevice
        case .backupFirst: return canKeepBackup
        case .replace: return true
        }
    }
    private let live: [MigrationFiles.Source]
    private let folder: URL
    private let local: URL
    private let imported: URL

    private static let fm = FileManager.default
    private static let snapshot = "current.zip"

    static func prepare(store: MigrationStore, zip: URL, sourceModified: Date? = nil) throws -> Self {
        let id = UUID(), folder = store.preview(id)
        let imported = folder.appendingPathComponent("incoming", isDirectory: true)
        let local = folder.appendingPathComponent("local", isDirectory: true)
        let snapshot = folder.appendingPathComponent(snapshot)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        var prepared = false
        defer { if !prepared { try? fm.removeItem(at: folder) } }
        try MigrationDatabase.during(.incoming) { try FishArchive.unpack(zip, into: imported) }
        let b = try MigrationChats.inspect(imported)
        let live: [MigrationFiles.Source]
        let a: MigrationChats
        do {
            live = try MigrationFiles.observed(store.data)
            try MigrationDatabase.during(.rollback) {
                try FishArchive.pack(store.data, to: snapshot)
                try FishArchive.unpack(snapshot, into: local)
            }
            a = try MigrationChats.inspect(local)
        } catch FishArchive.Failure.invalid {
            // The selected archive has already passed validation. Never skip the
            // rollback copy, or blame the archive for an uninitialized local home.
            throw Issue.localSnapshot
        }
        let supported = a.mergeable && b.mergeable
        let deviceFirst = supported && ((try? RecoveryRoster.plan(primary: a, donor: b, from: imported, into: local)) != nil)
        let backupFirst = supported && ((try? RecoveryRoster.plan(primary: b, donor: a, from: local, into: imported)) != nil)
        guard try MigrationFiles.observed(store.data) == live else { throw Issue.changed }
        try Task.checkCancellation()
        prepared = true
        return Self(id: id, sourceModified: sourceModified, current: a.summary, incoming: b.summary,
                    commonSessions: a.ids.intersection(b.ids).count,
                    commonBots: a.botIDs.intersection(b.botIDs).count,
                    canKeepDevice: deviceFirst, canKeepBackup: backupFirst, live: live, folder: folder,
                    local: local, imported: imported)
    }

    /// A plan is single use. All writes are into snapshots outside the engine
    /// root. Never mutate live files, even to make an incremental import.
    func stage(store: MigrationStore, mode: Mode) throws {
        let fm = Self.fm
        let selected = mode == .deviceFirst ? local : imported
        let donor = mode == .deviceFirst ? imported : local
        guard folder == store.preview(id), !fm.fileExists(atPath: store.marker.path),
              try MigrationFiles.observed(store.data) == live else { throw Issue.changed }
        try Task.checkCancellation()
        let profile = mode == .deviceFirst
            ? RecoveryProfile.read(store.data)
            : RecoveryProfile(id: id, moods: RecoveryProfile.inferredMoods(selected))
        if mode != .replace {
            guard supports(mode) else { throw Issue.incompatible }
            try MigrationChats.merge(from: donor, into: selected)
            try MigrationDatabase.during(.merged) { try MigrationFiles.validate(selected) }
        }
        try Task.checkCancellation()
        if mode != .deviceFirst {
            // Restoring old transcripts must not re-enable a delivery or
            // observation grant that was revoked since the ZIP was made.
            // Only the unpacked copy changes. The original ZIP stays intact.
            let grants = selected.appendingPathComponent(MigrationChats.home + "heartbeat-data/settings/bindings.json")
            if fm.fileExists(atPath: grants.path) {
                guard try fm.attributesOfItem(atPath: grants.path)[.type] as? FileAttributeType == .typeRegular
                    else { throw Issue.incompatible }
                try fm.removeItem(at: grants)
            }
        }
        try profile?.save(selected)
        try fm.moveItem(at: selected, to: store.staging(id))
        guard try MigrationFiles.observed(store.data) == live else { throw Issue.changed }
    }

    /// POSIX rename publishes one complete verified safety ZIP atomically on
    /// the same volume, independent of the external automatic backup rotation.
    func schedule(store: MigrationStore) throws {
        guard folder == store.preview(id), !Self.fm.fileExists(atPath: store.marker.path),
              Self.fm.fileExists(atPath: store.staging(id).path),
              try MigrationFiles.observed(store.data) == live else { throw Issue.changed }
        try Task.checkCancellation()
        let snapshot = folder.appendingPathComponent(Self.snapshot)
        guard rename(snapshot.path, store.safetyZip.path) == 0 else { throw FishArchive.Failure.access }
        try Task.checkCancellation()
        try store.schedule(id)
        try? Self.fm.removeItem(at: folder)
    }

    func discard(store: MigrationStore) {
        guard folder == store.preview(id) else { return }
        try? Self.fm.removeItem(at: folder)
        if !Self.fm.fileExists(atPath: store.marker.path) { try? Self.fm.removeItem(at: store.staging(id)) }
    }
}
