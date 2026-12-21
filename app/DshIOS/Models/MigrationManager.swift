import SwiftUI

@MainActor @Observable
final class MigrationManager {
    static let shared = MigrationManager()
    private let defaults = UserDefaults.standard
    private let store = MigrationStore.live
    private typealias Failure = FishArchive.Failure
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    private(set) var busy = false
    private(set) var pending = false
    private(set) var status: String?
    private(set) var folder = UserDefaults.standard.string(forKey: "fish.backup.folder")
    private(set) var needsFolder = UserDefaults.standard.bool(forKey: "fish.backup.reselect")
    private(set) var lastAttempt = UserDefaults.standard.object(forKey: "fish.backup.attempt") as? Date
    private(set) var lastResult = UserDefaults.standard.string(forKey: "fish.backup.result")
    var days = UserDefaults.standard.integer(forKey: "fish.backup.days") {
        didSet {
            defaults.set(days, forKey: "fish.backup.days")
            resumeTimer()
        }
    }

    struct Export: Identifiable {
        let id = UUID()
        let url: URL
    }
    private(set) var export: Export?
    var locked: Bool { busy || pending || export != nil }

    private init() {
        switch MigrationStore.boot {
        case .restored: status = String(localized: "已恢复备份，请重新配置凭据。")
        case .rolledBack: status = String(localized: "恢复未完成，已保留原数据。")
        default: break
        }
    }

    func interrupt() { running?.cancel() }

    func phase(_ phase: ScenePhase) {
        if phase == .active { resumeTimer() }
        else {
            timer?.cancel()
            interrupt()
        }
    }

    func resumeTimer() {
        timer?.cancel()
        guard days > 0, folder != nil, !needsFolder, !pending,
              UIApplication.shared.applicationState == .active else { return }
        timer = Task {
            while !Task.isCancelled {
                if !locked, let app = EngineConnection.shared.app, idle(app),
                   BackupFolder.due(days: days, success: defaults.object(forKey: "fish.backup.success") as? Date,
                                    failed: defaults.object(forKey: "fish.backup.failure") as? Date) {
                    start(.automatic)
                }
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
            }
        }
    }

    private func idle(_ app: AppModel) -> Bool {
        UIApplication.shared.applicationState == .active && EngineConnection.shared.app === app &&
            app.connected && !app.isRetired && app.idleForMigration && app.liveJobs.isEmpty &&
            !CallCenter.shared.active && !app.openBrowsers.contains(where: { $0.agentBusy })
    }

    /// Read both sources explicitly. Connected can precede the initial list and
    /// the jobs long poll. A failed read is never treated as an empty response.
    private func verify(_ app: AppModel) async throws {
        try Task.checkCancellation()
        guard idle(app) else { throw Failure.busy }
        do {
            let value = try await app.client.call("session/list", ["_request": [:]])
            guard case .array(let items) = value["items"],
                  !items.contains(where: { SessionSummary($0).running }) else { throw Failure.busy }
            var request = app.client.request(app.client.origin.appendingPathComponent("api/ios-jobs"))
            request.timeoutInterval = 10
            let (data, response) = try await app.client.session.data(for: request)
            let reply = try JSONDecoder().decode(JSON.self, from: data)
            guard (response as? HTTPURLResponse)?.statusCode == 200, reply["revision"].int != nil,
                  case .array(let jobs) = reply["jobs"], jobs.isEmpty, idle(app) else { throw Failure.busy }
        } catch { throw Failure.busy }
        try Task.checkCancellation()
    }

    private func utility<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let job = Task.detached(priority: .utility) { try Task.checkCancellation(); return try work() }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    func select(_ url: URL) {
        guard !locked else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let bookmark = try await utility { try BackupFolder.bookmark(url) }
                let oldBookmark = defaults.data(forKey: "fish.backup.bookmark")
                defaults.set(bookmark, forKey: "fish.backup.bookmark")
                defaults.set(url.lastPathComponent, forKey: "fish.backup.folder")
                if oldBookmark != bookmark {
                    defaults.removeObject(forKey: "fish.backup.history")
                }
                defaults.removeObject(forKey: "fish.backup.success")
                defaults.removeObject(forKey: "fish.backup.failure")
                defaults.set(false, forKey: "fish.backup.reselect")
                folder = url.lastPathComponent
                needsFolder = false
                status = nil
                resumeTimer()
            } catch { status = String(localized: "文件夹权限已失效，请重新选择。") }
        }
    }

    func pickerFailed() { status = String(localized: "无法读取所选文件，请检查权限。") }

    func exported(_ ok: Bool) {
        guard let export else { return }
        self.export = nil
        status = ok ? String(localized: "备份成功") : String(localized: "备份已取消，请在前台空闲时重试。")
        let dir = export.url.deletingLastPathComponent()
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: dir) }
    }

    enum Action { case restore(URL), export, save, automatic }

    func start(_ action: Action) {
        guard !locked else { return }
        let automatic: Bool
        if case .automatic = action { automatic = true } else { automatic = false }
        let restoring: Bool
        if case .restore = action { restoring = true } else { restoring = false }
        guard let app = EngineConnection.shared.app, idle(app) else {
            if !automatic { status = String(localized: "请先暂停会话、通话或后台任务，等待引擎空闲后再试。") }
            return
        }
        busy = true
        status = restoring ? String(localized: "恢复准备中") : String(localized: "正在备份")
        running = Task {
            defer { busy = false; running = nil }
            var ok = false
            do {
                try await verify(app)
                status = try await perform(action, app: app, automatic: automatic)
                ok = true
            } catch {
                status = message(error, restoring: restoring)
            }
            if automatic {
                lastAttempt = Date()
                lastResult = status
                defaults.set(lastAttempt, forKey: "fish.backup.attempt")
                defaults.set(lastResult, forKey: "fish.backup.result")
                defaults.set(lastAttempt, forKey: ok ? "fish.backup.success" : "fish.backup.failure")
                if ok { defaults.removeObject(forKey: "fish.backup.failure") }
            }
        }
    }

    private func perform(_ action: Action, app: AppModel, automatic: Bool) async throws -> String? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("Fish-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        var handedOff = false
        defer {
            if !handedOff { Task.detached(priority: .utility) { try? fm.removeItem(at: dir) } }
        }
        let zip = dir.appendingPathComponent(BackupFolder.name(automatic: automatic))
        let store = self.store
        if case .restore(let source) = action {
            let id = UUID(), stage = store.staging(id)
            do {
                try await utility {
                    try BackupFolder.read(source, to: zip)
                    try FishArchive.unpack(zip, into: stage)
                }
                try await verify(app)
                try store.schedule(id)
                pending = true
                timer?.cancel()
                return String(localized: "完全退出 Fish 并重新打开以完成恢复。重启前的新更改不会合并。")
            } catch {
                Task.detached(priority: .utility) { try? fm.removeItem(at: stage) }
                throw error
            }
        }
        try await utility { try FishArchive.pack(store.data, to: zip) }
        try await verify(app)
        if case .export = action {
            handedOff = true
            export = Export(url: zip)
            return nil
        }
        guard let bookmark = defaults.data(forKey: "fish.backup.bookmark") else { throw Failure.folder }
        let history = defaults.stringArray(forKey: "fish.backup.history") ?? []
        let saved = try await utility {
            try BackupFolder.save(zip, bookmark: bookmark, automatic: automatic, history: history)
        }
        if automatic {
            defaults.set(saved, forKey: "fish.backup.history")
            if saved.count > 3 { return String(localized: "已保存备份，但未能清理旧的自动备份。") }
        }
        return String(localized: "备份成功")
    }

    private func message(_ error: Error, restoring: Bool) -> String {
        if Task.isCancelled || error is CancellationError { return String(localized: "备份已取消，请在前台空闲时重试。") }
        switch error as? Failure {
        case .invalid: return String(localized: "备份包无效、损坏或包含不安全路径。")
        case .limit: return String(localized: "备份超出大小或文件数量限制，或可用空间不足。")
        case .database: return String(localized: "无法验证数据库，请检查备份或稍后重试。")
        case .busy: return String(localized: "请先暂停会话、通话或后台任务，等待引擎空闲后再试。")
        case .folder:
            needsFolder = true
            defaults.set(true, forKey: "fish.backup.reselect")
            timer?.cancel()
            return String(localized: "文件夹权限已失效，请重新选择。")
        case .access: return String(localized: "无法读取所选文件，请检查权限。")
        case nil: return restoring ? String(localized: "恢复失败，请检查文件或剩余空间。") : String(localized: "备份失败，请检查可用空间和目录权限。")
        }
    }
}
