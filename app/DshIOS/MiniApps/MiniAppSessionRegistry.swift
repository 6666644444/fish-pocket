import Darwin
import Foundation

/// Stored outside the engine's virtual filesystem and outside any Mini App.
/// The folder's identity survives publication but changes on delete/recreate.
@MainActor
final class MiniAppSessionRegistry {
    static let shared = MiniAppSessionRegistry(file: EnginePaths.data.appending(path: "firefly-mini-app-sessions.json"))

    private struct DirectoryIdentity: Codable, Equatable {
        let device: Int64
        let inode: UInt64
        let birthSeconds: Int64
        let birthNanos: Int64

        init?(folder: URL) {
            var info = stat()
            let path = folder.path.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
            guard path.withCString({ lstat($0, &info) }) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
            device = Int64(info.st_dev)
            inode = info.st_ino
            birthSeconds = Int64(info.st_birthtimespec.tv_sec)
            birthNanos = Int64(info.st_birthtimespec.tv_nsec)
        }
    }

    private struct Installation: Codable {
        let id: UUID
        let directory: DirectoryIdentity
    }

    private struct State: Codable {
        var installations: [String: Installation] = [:]
        var ledger = MiniAppSessionLedger()
    }

    private let file: URL
    private let resolve: (String) -> URL?

    init(file: URL, resolve: @escaping (String) -> URL? = MiniAppStore.folder) {
        self.file = file
        self.resolve = resolve
    }

    private func load() throws -> State {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let limit = 4 * 1024 * 1024
            guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try JSONDecoder().decode(State.self, from: data)
        }
        // Foundation's FileHandle initializer can report either Cocoa missing-file code.
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return State()
        }
    }

    private func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)
        guard data.count <= 4 * 1024 * 1024 else { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: file, options: .atomic)
    }

    private func identity(of app: MiniApp) -> DirectoryIdentity? {
        guard resolve(app.id) == app.folder else { return nil }
        return DirectoryIdentity(folder: app.folder)
    }

    func begin(_ app: MiniApp) throws -> UUID? {
        guard let directory = identity(of: app) else { return nil }
        var state = try load()
        if let current = state.installations[app.id], current.directory == directory { return current.id }
        if let former = state.installations[app.id] { state.ledger.removeInstallation(former.id) }
        let next = Installation(id: UUID(), directory: directory)
        state.installations[app.id] = next
        try save(state)
        return next.id
    }

    func record(_ session: String, app: MiniApp, workspaceID: String, installation: UUID) throws -> Bool {
        var state = try load()
        guard let current = state.installations[app.id], current.id == installation,
              identity(of: app) == current.directory,
              state.ledger.recordCreatedSession(session, appID: app.id, workspaceID: workspaceID, installation: installation) else { return false }
        try save(state)
        return true
    }

    func isCurrent(_ app: MiniApp, installation: UUID) throws -> Bool {
        try currentInstallation(app) == installation
    }

    func currentInstallation(_ app: MiniApp) throws -> UUID? {
        guard let current = try load().installations[app.id], identity(of: app) == current.directory else { return nil }
        return current.id
    }

    func permits(_ session: String, app: MiniApp, workspaceID: String, liveSessions: Set<String>, installation: UUID? = nil) throws -> Bool {
        let state = try load()
        guard let current = state.installations[app.id], installation == nil || installation == current.id,
              identity(of: app) == current.directory else { return false }
        return state.ledger.permits(session, appID: app.id, workspaceID: workspaceID, installation: current.id, liveSessions: liveSessions)
    }

    func forgetIfRemoved(_ app: MiniApp) throws {
        var state = try load()
        guard let former = state.installations[app.id], identity(of: app) != former.directory else { return }
        state.installations.removeValue(forKey: app.id)
        state.ledger.removeInstallation(former.id)
        try save(state)
    }

    func ownedSessions(app: MiniApp, workspaceID: String, liveSessions: Set<String>) throws -> Set<String> {
        let state = try load()
        guard let current = state.installations[app.id], identity(of: app) == current.directory else { return [] }
        return Set(liveSessions.filter {
            state.ledger.permits($0, appID: app.id, workspaceID: workspaceID, installation: current.id, liveSessions: liveSessions)
        })
    }
}
