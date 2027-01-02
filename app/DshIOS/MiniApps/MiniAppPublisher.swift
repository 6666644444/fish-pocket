import CryptoKit
import Foundation

/// An app has two states. What the agent writes in `~/apps/<id>` is the working copy: the agent's
/// browser shows it, compiled as it is asked for. What the user opens is the published copy in
/// `.build` beside it: every file, JSX and TypeScript already compiled, so opening an app never
/// compiles, and nothing the system may clear (the caches) is needed to open it.
///
/// An app is published when the agent's turn ends, when the list of apps is read, and, the
/// first time, when it is opened. While an agent works, an app opens as last published: a half
/// written one is never shown. The copy before is kept in `.build-previous`.
actor MiniAppPublisher {
    static let shared = MiniAppPublisher()

    static let buildFolder = ".build"
    static let previousFolder = ".build-previous"
    private static let manifest = "build.json"

    /// Set from the session list: an agent of this phone is working, maybe on an app.
    @MainActor static var agentBusy = false

    enum Outcome: Equatable, Sendable {
        case ready
        case sourceUnavailable
        case compilationFailed(String)
        case writeFailed
    }

    private let sourceFolder: @Sendable (String) -> URL?
    private var running: [URL: Task<Outcome, Never>] = [:]

    init(sourceFolder: @escaping @Sendable (String) -> URL? = { MiniAppStore.folder($0) }) {
        self.sourceFolder = sourceFolder
    }

    /// A catalog refresh and the first opening can arrive together. Join the build
    /// for this exact folder. While the agent works, prefer a usable publication.
    @discardableResult
    func publish(_ app: MiniApp, agentBusy: Bool = false) async -> Outcome {
        guard let folder = sourceFolder(app.id), folder == app.folder else { return .sourceUnavailable }
        if agentBusy, Self.served(folder) != nil { return .ready }
        if let task = running[folder] { return await task.value }
        let task = Task.detached(priority: .userInitiated) { Self.build(folder) }
        running[folder] = task
        let outcome = await task.value
        running[folder] = nil
        return outcome
    }

    /// A manifest alone is not a page. Older versions could publish just build.json
    /// after finding zero sources. Such a copy must not shadow a working previous
    /// release, authorize the native bridge, or short-circuit the next build.
    nonisolated static func served(_ folder: URL) -> URL? {
        snapshot(buildFolder, in: folder) ?? snapshot(previousFolder, in: folder)
    }

    private nonisolated static func snapshot(_ name: String, in folder: URL) -> URL? {
        guard let build = MiniAppFiles.directory(name, in: folder),
              MiniAppFiles.regularFile(manifest, in: build) != nil,
              MiniApp.entry(in: build) != nil else { return nil }
        return build
    }

    // MARK: Building

    private nonisolated static func published(_ folder: URL) -> String? {
        guard let active = served(folder), let file = MiniAppFiles.regularFile(manifest, in: active),
              let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["fingerprint"] as? String
    }

    private typealias Source = (path: String, file: URL)

    private nonisolated static func fingerprint(_ sources: [Source]) throws -> String {
        var lines = [MiniAppCompiler.version]
        for (path, file) in sources {
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            lines.append("\(path)\t\(values.fileSize ?? 0)\t\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)")
        }
        return SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// An iPhone can spell the same container /var/... and /private/var/....
    /// Assemble relative paths from child names instead of subtracting an absolute
    /// URL prefix. Validate each component from the opened directory, including
    /// before descending. Never walk hidden snapshots or the SDK's private store.
    private nonisolated static func sources(_ folder: URL) throws -> [Source] {
        var pending = [(prefix: "", directory: folder)]
        var found: [Source] = []
        while let (prefix, directory) = pending.popLast() {
            let children = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            )
            for child in children {
                let name = child.lastPathComponent
                guard name.utf8.first != 0x2E, let item = MiniAppFiles.item(name, in: directory) else { continue }
                let path = prefix + name
                if item.isDirectory {
                    pending.append((path + "/", item.url))
                } else {
                    found.append((path, item.url))
                }
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// Publish exactly the inputs we fingerprinted. An empty or failed build must
    /// never move a working copy out of the way or leave a successful manifest.
    nonisolated static func build(_ folder: URL) -> Outcome {
        func fallback(_ failure: Outcome) -> Outcome {
            served(folder) == nil ? failure : .ready
        }
        guard let entry = MiniApp.entry(in: folder),
              let inputs = try? sources(folder), !inputs.isEmpty,
              let fingerprint = try? fingerprint(inputs) else { return fallback(.sourceUnavailable) }
        if published(folder) == fingerprint { return .ready }
        let files = FileManager.default
        let staging = folder.appending(path: ".build-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: staging) }
        do {
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
            for (path, file) in inputs {
                guard MiniAppFiles.regularFile(path, in: folder) == file else { return fallback(.sourceUnavailable) }
                let target = staging.appending(path: path)
                try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let ext = file.pathExtension.lowercased()
                if ["jsx", "tsx", "ts", "js"].contains(ext), !file.lastPathComponent.hasSuffix(".min.js") {
                    guard let source = try? String(contentsOf: file, encoding: .utf8) else { return fallback(.sourceUnavailable) }
                    guard case let .success(code) = MiniAppCompiler.shared.compile(source, file: file.lastPathComponent) else {
                        return fallback(.compilationFailed(path))
                    }
                    try Data(code.utf8).write(to: target)
                } else {
                    try files.copyItem(at: file, to: target)
                }
            }
            guard MiniApp.entry(in: staging)?.lastPathComponent == entry.lastPathComponent else {
                return fallback(.sourceUnavailable)
            }
            let info: [String: Any] = ["fingerprint": fingerprint, "compiler": MiniAppCompiler.version,
                                       "builtAt": Date.now.timeIntervalSince1970, "publicationID": UUID().uuidString]
            try JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]).write(to: staging.appending(path: manifest))

            let current = folder.appending(path: buildFolder, directoryHint: .isDirectory)
            let previous = folder.appending(path: previousFolder, directoryHint: .isDirectory)
            if files.fileExists(atPath: current.path) {
                if snapshot(buildFolder, in: folder) == nil, snapshot(previousFolder, in: folder) != nil {
                    // Never rotate an unusable copy over the only working backup.
                    // Only retire a failed publication we recognize, not an unknown path.
                    guard let incomplete = MiniAppFiles.directory(buildFolder, in: folder),
                          MiniAppFiles.regularFile(manifest, in: incomplete) != nil else { return .ready }
                    let retired = folder.appending(path: ".build-incomplete-\(UUID().uuidString)", directoryHint: .isDirectory)
                    try files.moveItem(at: current, to: retired)
                    try files.moveItem(at: staging, to: current)
                    try? files.removeItem(at: retired)
                    return .ready
                }
                try? files.removeItem(at: previous)
                try files.moveItem(at: current, to: previous)
            }
            try files.moveItem(at: staging, to: current)
            return .ready
        } catch {
            return fallback(.writeFailed)
        }
    }
}
