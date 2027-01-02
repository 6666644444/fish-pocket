import Foundation

/// The bookmark and the exact names issued for this folder stay on this device.
enum BackupFolder {
    typealias Failure = FishArchive.Failure

    static func due(days: Int, success: Date?, failed: Date?, now: Date = Date()) -> Bool {
        guard [1, 3, 7].contains(days) else { return false }
        if let failed, now.timeIntervalSince(failed) < 3600 { return false }
        return success.map { now.timeIntervalSince($0) >= Double(days) * 86400 } ?? true
    }

    private static func external(_ url: URL) -> Bool {
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        let path = url.resolvingSymlinksInPath().path
        return url.isFileURL && path != home && !path.hasPrefix(home + "/")
    }

    static func bookmark(_ url: URL) throws -> Data {
        guard url.startAccessingSecurityScopedResource() else { throw Failure.folder }
        defer { url.stopAccessingSecurityScopedResource() }
        guard external(url), try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw Failure.folder }
        return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func name(automatic: Bool, now: Date = Date()) -> String {
        let stamp = now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
        return (automatic ? "Fish-Auto-" : "Fish-") + stamp + "-" + UUID().uuidString + ".zip"
    }

    /// A one-off restore never bookmarks this folder or rotates its files.
    static func read(_ selection: URL, fromFolder: Bool, to local: URL) throws -> RecoveryImport.Receipt {
        let scoped = selection.startAccessingSecurityScopedResource()
        defer { if scoped { selection.stopAccessingSecurityScopedResource() } }
        let source: URL
        if fromFolder {
            source = try coordinatedRead(selection) { try RecoveryImport.singleZIP(in: $0) }
        } else {
            source = selection
        }
        // Some providers vend a separate scope for the child. Keep both
        // grants alive until the entire private copy has finished.
        let childScope = fromFolder && source.startAccessingSecurityScopedResource()
        defer { if childScope { source.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        return try coordinatedRead(source) { file in
            let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let fingerprint = try RecoveryImport.copy(file, to: local)
            return RecoveryImport.Receipt(name: source.lastPathComponent, modified: modified, fingerprint: fingerprint)
        }
    }

    private static func coordinatedRead<T>(_ source: URL, body: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &error) { file in
            result = Result { try body(file) }
        }
        guard error == nil, let result else { throw Failure.access }
        return try result.get()
    }

    static func save(_ zip: URL, bookmark: Data, automatic: Bool, history: [String]) throws -> [String] {
        var stale = false
        guard let folder = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
              !stale, folder.startAccessingSecurityScopedResource() else { throw Failure.folder }
        defer { folder.stopAccessingSecurityScopedResource() }
        guard external(folder) else { throw Failure.folder }
        var error: NSError?
        var result: Result<[String], Error>?
        NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &error) { dir in
            result = Result { try publish(zip, in: dir, automatic: automatic, history: history) }
        }
        guard error == nil, let result else { throw Failure.folder }
        return try result.get()
    }

    static func publish(_ zip: URL, in folder: URL, automatic: Bool, history: [String]) throws -> [String] {
        let fm = FileManager.default
        let leaf = name(automatic: automatic)
        let temp = folder.appendingPathComponent(leaf + ".tmp")
        let final = folder.appendingPathComponent(leaf)
        guard !fm.fileExists(atPath: temp.path) else { throw Failure.folder }
        defer { try? fm.removeItem(at: temp) }
        do {
            try RecoveryImport.copy(zip, to: temp)
            try FishArchive.unpack(temp)
            try Task.checkCancellation()
            try fm.moveItem(at: temp, to: final)
        } catch {
            if (error as NSError).code == NSFileWriteNoPermissionError || (error as? Failure) == .access { throw Failure.folder }
            throw error
        }
        guard automatic else { return history }
        let issued = [leaf] + history.filter {
            $0.range(of: #"^Fish-Auto-[0-9TZ-]+-[A-F0-9-]{36}\.zip$"#, options: .regularExpression) != nil
        }
        var keep = Array(issued.prefix(3))
        for old in issued.dropFirst(3) where !keep.contains(old) {
            let url = folder.appendingPathComponent(old)
            do {
                let attrs = try fm.attributesOfItem(atPath: url.path)
                guard attrs[.type] as? FileAttributeType == .typeRegular else { continue }
                try fm.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { continue }
            catch { keep.append(old) }
        }
        return keep
    }
}
