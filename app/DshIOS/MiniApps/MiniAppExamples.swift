import CryptoKit
import Foundation

/// The apps 我的应用 starts with (MiniAppExamples in the bundle, one folder each): copied into
/// `~/apps` once, so they are the user's like any other. One the user deletes stays deleted, and
/// one added in a later version arrives with it.
enum MiniAppExamples {
    private static let offeredKey = "dsh.miniApps.examplesOffered"
    /// The examples actually copied in: an app of the user's own by an example's name was not.
    private static let installedKey = "dsh.miniApps.examplesInstalled"
    @MainActor private static var done = false

    /// The apps Mini Apps marks as examples, so nobody takes them for a catalog of ours. Installs
    /// from before this was recorded fall back to what was offered.
    static var ids: Set<String> {
        let defaults = UserDefaults.standard
        return Set(defaults.stringArray(forKey: installedKey) ?? defaults.stringArray(forKey: offeredKey) ?? [])
    }

    @MainActor
    static func install() {
        guard !done, let home = MiniAppStore.home,
              let source = Bundle.main.url(forResource: "MiniAppExamples", withExtension: nil) else { return }
        let files = FileManager.default
        if MiniAppStore.root == nil {
            try? files.createDirectory(at: home.appending(path: "apps", directoryHint: .isDirectory), withIntermediateDirectories: false)
        }
        guard let root = MiniAppStore.root else { return }
        done = true
        renew(from: source, in: root)
        var offered = Set(UserDefaults.standard.stringArray(forKey: offeredKey) ?? [])
        let ids = ((try? files.contentsOfDirectory(atPath: source.path)) ?? []).filter(MiniApp.validId).sorted()
        guard ids.contains(where: { !offered.contains($0) }) else { return }
        var installed = self.ids
        for id in ids where !offered.contains(id) {
            let target = root.appending(path: id, directoryHint: .isDirectory)
            // An app of the user's own by that name stays as it is.
            if !files.fileExists(atPath: target.path),
               (try? files.copyItem(at: source.appending(path: id, directoryHint: .isDirectory), to: target)) != nil {
                installed.insert(id)
            }
            offered.insert(id)
        }
        UserDefaults.standard.set(offered.sorted(), forKey: offeredKey)
        UserDefaults.standard.set(installed.sorted(), forKey: installedKey)
    }

    /// Goes up when an example in the bundle is redone.
    private static let revision = 3
    private static let revisionKey = "dsh.miniApps.examplesRevision"
    /// The examples as earlier versions shipped them (`fingerprint`). A copy still like one of
    /// these is replaced by the bundle's; one the user had changed is theirs and stays. What the
    /// example stored is kept either way, so a redone example must still read it.
    private static let shipped: [String: Set<String>] = [
        "days": ["3f54f6ad6835d2b6ac046cb67ccd96b968d8dc32d39331529c14a9d5de15f8a1", "481a122d6f5596d6019031eacb23b8c785e61fe7cf7e0c4dc378779f7ecb8af7",
                 // Before it had sounds.
                 "f9213fccd8d93c1f5854e6ec419a7110f12694774f3085ac4d054eca69215753"],
        "fruit-flip": ["96e31adcc741eb0546eb624a182bb4ef9cd7218b5477514522356754df8a19e1", "8c0e579fdb041662afd774abdd843ea5b2b613e8be2e5234306c53df1570d1fe",
                       // Before it had sounds.
                       "3d1d511f9ea001908f79458724d9e8810c810586b3997ef8f63988b0e678807c"],
        // The same sources as now: this one only gained its icon.
        "pomodoro": ["b788c2e2be8b9f37fb46bc8ecfadb80c8f7db44624e00660b6e9883d78cdfc84"],
    ]

    // Days v2 → v3. Only these two files changed. Keep the directory, SDK
    // storage, published pages and every other file in place.
    private static let oldDaysLayout: [String: (bytes: Int, digest: String)] = [
        "App.jsx": (12782, "df46aa93faa49028164814033ff160ebb92d0455c6a5f4b7efe8a5532f87d359"),
        "style.css": (11823, "bc8a0ee7261f6dd2d7ceeeeb0799928ac0cb77e391a12f1f113074b33229ec9e"),
    ]

    /// Inspect all visible files before writing any. A file already at the
    /// bundled version can also be the result of an interrupted refresh.
    static func refreshUneditedFiles(
        in folder: URL, from bundle: URL, originals: [String: (bytes: Int, digest: String)]
    ) throws {
        let files = FileManager.default
        func names(_ url: URL) throws -> Set<String> {
            Set(try files.contentsOfDirectory(atPath: url.path).filter { !$0.hasPrefix(".") })
        }
        let expected = try names(bundle)
        guard try names(folder) == expected, expected.isSuperset(of: originals.keys) else { return }
        var pending: [(file: URL, before: Data, after: Data)] = []
        for name in expected.sorted() {
            guard let file = MiniAppFiles.regularFile(name, in: folder),
                  let fresh = MiniAppFiles.regularFile(name, in: bundle) else { return }
            if files.contentsEqual(atPath: file.path, andPath: fresh.path) { continue }
            guard let old = originals[name],
                  try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == old.bytes else { return }
            let data = try Data(contentsOf: file)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == old.digest else { return }
            pending.append((file, data, try Data(contentsOf: fresh)))
        }
        for (file, before, after) in pending {
            // A new edit can arrive while we inspect the remaining files.
            guard MiniAppFiles.regularFile(file.lastPathComponent, in: folder) == file,
                  try Data(contentsOf: file) == before else { return }
            try after.write(to: file, options: .atomic)
        }
    }

    private static func renew(from source: URL, in root: URL) {
        let defaults = UserDefaults.standard
        let installed = defaults.integer(forKey: revisionKey)
        guard installed < revision else { return }
        if installed < 2 {
            renewLegacyExamples(from: source, in: root)
            defaults.set(2, forKey: revisionKey)
        }
        if installed < 3, ids.contains("days"), let target = MiniAppFiles.directory("days", in: root) {
            guard let bundle = MiniAppFiles.directory("days", in: source) else { return }
            do {
                try refreshUneditedFiles(in: target, from: bundle, originals: oldDaysLayout)
            } catch {
                // Retry a transient read/write failure at next launch.
                return
            }
        }
        defaults.set(revision, forKey: revisionKey)
    }

    private static func renewLegacyExamples(from source: URL, in root: URL) {
        let files = FileManager.default
        for id in ids {
            guard let earlier = shipped[id], let target = MiniAppFiles.directory(id, in: root),
                  let now = fingerprint(target), earlier.contains(now) else { continue }
            let fresh = root.appending(path: ".\(id)-renewed", directoryHint: .isDirectory)
            try? files.removeItem(at: fresh)
            guard (try? files.copyItem(at: source.appending(path: id, directoryHint: .isDirectory), to: fresh)) != nil else { continue }
            _ = try? files.replaceItemAt(target, withItemAt: fresh)
        }
    }

    /// SHA-256 over the example's three source files, in this order.
    private static func fingerprint(_ folder: URL) -> String? {
        var hash = SHA256()
        for name in ["App.jsx", "style.css", "i18n.js"] {
            guard let file = MiniAppFiles.regularFile(name, in: folder),
                  let data = try? Data(contentsOf: file) else { return nil }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
