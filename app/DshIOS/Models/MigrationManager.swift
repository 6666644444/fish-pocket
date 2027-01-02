import SwiftUI

@MainActor @Observable
final class MigrationManager {
    static let shared = MigrationManager()
    private let defaults = UserDefaults.standard
    private let store = MigrationStore.live
    private typealias Failure = FishArchive.Failure
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    // The page owns the request. A disappearing page must not strand a lock.
    @ObservationIgnored private weak var picking: RecoveryPicker.Request?
    private(set) var busy = false
    private(set) var preview: MigrationRestore?
    private(set) var receipt: RecoveryImport.Receipt?
    private(set) var pendingID: UUID?
    private(set) var hasSnapshot = false
    var pending: Bool { pendingID != nil }
    var canUndo: Bool { !locked && store.canUndo }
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
    var locked: Bool { busy || pending || export != nil || preview != nil }

    private init() {
        hasSnapshot = FileManager.default.fileExists(atPath: store.safetyZip.path)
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
                if picking == nil, !locked, let app = EngineConnection.shared.app, idle(app),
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

    private func select(_ url: URL) {
        guard picking == nil, !locked else { return }
        status = nil
        busy = true
        running = Task {
            defer { busy = false; running = nil }
            do {
                try Task.checkCancellation()
                let bookmark = try await utility { try BackupFolder.bookmark(url) }
                // Bookmark resolution may finish after Cancel or backgrounding.
                // Keep the previous destination and its rotation history intact.
                try Task.checkCancellation()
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
            } catch {
                status = Task.isCancelled || error is CancellationError
                    ? String(localized: "备份已取消，请在前台空闲时重试。")
                    : String(localized: "文件夹权限已失效，请重新选择。")
            }
        }
    }

    func beginPick(_ kind: RecoveryPicker.Kind) -> RecoveryPicker.Request? {
        guard picking == nil, !locked else { return nil }
        let request = RecoveryPicker.Request(kind)
        status = nil
        picking = request
        return request
    }

    func endPick(_ request: RecoveryPicker.Request) {
        guard picking === request else { return }
        picking = nil
        if request.finish(nil), request.kind != .backupFolder {
            status = String(localized: "没有收到文件或文件夹。也可在“文件”中拷贝 ZIP，再回到这里粘贴。")
        }
        guard let result = request.result else { return }
        switch result {
        case .failure(let error): status = message(error, restoring: true)
        case .success(let url):
            switch request.kind {
            case .zip: start(.inspect(.file(url)))
            case .restoreFolder: start(.inspect(.folder(url)))
            case .backupFolder: select(url)
            }
        }
    }

    func paste(_ providers: [NSItemProvider]) {
        guard picking == nil, !locked else { return }
        do { start(.inspect(try MigrationInput.pasted(providers))) }
        catch { status = String(localized: "请在“文件”中只拷贝一个备份 ZIP，或改选文件夹。") }
    }

    func exported(_ ok: Bool) {
        guard let export else { return }
        self.export = nil
        status = ok ? String(localized: "备份成功") : String(localized: "备份已取消，请在前台空闲时重试。")
        let dir = export.url.deletingLastPathComponent()
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: dir) }
    }

    enum Action {
        case inspect(MigrationInput), apply(MigrationRestore.Mode), undo, export, save, automatic
    }

    private var inspecting = false

    func leavePreview() {
        if inspecting { interrupt() }
        else { dismissPreview() }
    }

    func dismissPreview() {
        guard !busy, let plan = preview else { return }
        preview = nil
        receipt = nil
        status = nil
        let store = self.store
        Task.detached(priority: .utility) { plan.discard(store: store) }
    }

    func cancelPending() {
        guard !busy, let id = pendingID else { return }
        do {
            try store.cancel(id)
            pendingID = nil
            status = String(localized: "已取消切换，当前数据保持不变。")
            resumeTimer()
        } catch { status = String(localized: "无法安全取消切换，请完全退出并重新打开 Fish。") }
    }

    private func staged(_ id: UUID) -> String {
        pendingID = id
        timer?.cancel()
        return String(localized: "完全退出 Fish 并重新打开以完成恢复。重启前的新更改不会合并。")
    }

    /// Available on the startup trouble screen when Node has exited. Only
    /// writes an intent for the next boot, never touches a running directory.
    func undoAfterExit() {
        guard canUndo, case .exited = NodeEngine.shared.phase else { return }
        do { status = staged(try store.scheduleUndo()) }
        catch { status = message(error, restoring: true) }
    }

    func shareSnapshot() {
        guard picking == nil, !busy, preview == nil, export == nil, hasSnapshot else { return }
        status = nil
        busy = true
        let snapshot = store.safetyZip
        running = Task {
            defer { busy = false; running = nil }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                let file = dir.appendingPathComponent(snapshot.lastPathComponent)
                try await utility {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                    try FileManager.default.copyItem(at: snapshot, to: file)
                    try FishArchive.unpack(file)
                }
                try Task.checkCancellation()
                export = Export(url: file)
            } catch {
                Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: dir) }
                status = message(error, restoring: false)
            }
        }
    }

    func start(_ action: Action) {
        guard picking == nil, !busy, !pending, export == nil else { return }
        if case .apply = action {
            guard preview != nil else { return }
        } else if preview != nil { return }
        let automatic: Bool
        if case .automatic = action { automatic = true } else { automatic = false }
        let restoring: Bool
        switch action {
        case .inspect, .apply, .undo: restoring = true
        default: restoring = false
        }
        guard let app = EngineConnection.shared.app, idle(app) else {
            if !automatic { status = String(localized: "请先暂停会话、通话或后台任务，等待引擎空闲后再试。") }
            return
        }
        busy = true
        if case .inspect = action { inspecting = true }
        status = restoring ? String(localized: "恢复准备中") : String(localized: "正在备份")
        running = Task {
            defer {
                inspecting = false
                hasSnapshot = FileManager.default.fileExists(atPath: store.safetyZip.path)
                busy = false
                running = nil
            }
            var ok = false
            do {
                try await verify(app)
                status = try await perform(action, app: app, automatic: automatic)
                ok = true
            } catch {
                var detail = message(error, restoring: restoring)
                if case .inspect = action, let receipt {
                    if !Task.isCancelled, !(error is CancellationError) {
                        detail += "\n" + receipt.fingerprint.label
                    }
                    self.receipt = nil
                }
                status = detail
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
        switch action {
        case .inspect(let source):
            status = String(localized: "正在读取备份…")
            let receipt: RecoveryImport.Receipt
            switch source {
            case .file(let file):
                receipt = try await utility { try BackupFolder.read(file, fromFolder: false, to: zip) }
            case .folder(let folder):
                receipt = try await utility { try BackupFolder.read(folder, fromFolder: true, to: zip) }
            case .paste(let provider):
                receipt = try await MigrationInput.receive(provider, to: zip)
            }
            try Task.checkCancellation()
            self.receipt = receipt
            status = String(localized: "正在校验 ZIP 和本机回滚副本…")
            let plan = try await utility {
                try MigrationRestore.prepare(store: store, zip: zip, sourceModified: receipt.modified)
            }
            do {
                try await verify(app)
                try Task.checkCancellation()
            } catch {
                Task.detached(priority: .utility) { plan.discard(store: store) }
                throw error
            }
            preview = plan
            return nil
        case .apply(let mode):
            guard let plan = preview, plan.supports(mode) else { throw MigrationRestore.Issue.incompatible }
            preview = nil
            receipt = nil
            do {
                try await utility { try plan.stage(store: store, mode: mode) }
                try await verify(app)
                try await utility { try plan.schedule(store: store) }
                return staged(plan.id)
            } catch {
                Task.detached(priority: .utility) { plan.discard(store: store) }
                throw error
            }
        case .undo: return staged(try store.scheduleUndo())
        default: break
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
        if Task.isCancelled || error is CancellationError {
            return restoring ? String(localized: "恢复已取消，请在前台空闲时重试。") : String(localized: "备份已取消，请在前台空闲时重试。")
        }
        if let issue = error as? MigrationDatabase.Issue {
            let description: String
            switch issue.scope {
            case .incoming:
                description = String(localized: "ZIP 已读到，但备份中的数据库未通过校验。本机数据未更改。")
            case .rollback:
                description = String(localized: "ZIP 校验通过，但本机数据库无法生成回滚副本。请保留当前应用和原 ZIP。")
            case .merged:
                description = String(localized: "合并后的数据库未通过校验，未安排切换。")
            case .export:
                description = String(localized: "无法备份本机数据库。请保留当前应用和数据。")
            }
            return description + "\n" + issue.diagnostic
        }
        if let issue = error as? RecoveryImport.Issue {
            switch issue {
            case .missing: return String(localized: "文件夹里没有 ZIP。请放入原始压缩包，不要解压。")
            case .multiple: return String(localized: "找到多个 ZIP。请把要恢复的那一个单独放进新文件夹。")
            }
        }
        if let issue = error as? MigrationRestore.Issue {
            switch issue {
            case .localSnapshot:
                return String(localized: "ZIP 已通过校验，但无法创建本机回滚副本。请先完成 Fish 初始化，再尝试导出本机备份。")
            case .changed: return String(localized: "预览后本机数据有变化，请重新选择备份。")
            case .conflict, .incompatible:
                return String(localized: "无法安全合并，已保留两边的数据。请先单独导出本机备份。")
            }
        }
        switch error as? Failure {
        case .invalid: return String(localized: "备份包无效、损坏或包含不安全路径。")
        case .limit: return String(localized: "备份超出大小或文件数量限制，或可用空间不足。")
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
