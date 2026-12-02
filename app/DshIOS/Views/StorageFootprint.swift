import Foundation
import SwiftUI

/// Where the app keeps what the storage pages count, in the groups those pages show. Every
/// folder here is one the app or the engine writes; the cache ones are derivatives, the
/// conversation ones are the messages themselves.
enum StorageFootprint {
    /// One cache, by the id the clear page lists it under.
    enum Cache: String, CaseIterable, Identifiable {
        case pluginStore = "plugin-store"
        case miniApps = "mini-apps"
        case voiceMessages = "voice-messages"
        case requestImages = "request-images"

        var id: String { rawValue }

        var url: URL {
            switch self {
            case .pluginStore: StorageFootprint.cachesRoot.appendingPathComponent("plugin-store", isDirectory: true)
            case .miniApps: StorageFootprint.cachesRoot.appendingPathComponent("miniapp-compiled", isDirectory: true)
            case .voiceMessages: StorageFootprint.cachesRoot.appendingPathComponent("voice-messages", isDirectory: true)
            case .requestImages: StorageFootprint.requestImagesFolder
            }
        }
    }

    /// Written again on demand: clearing costs a re-download or a recompile, nothing else.
    static var cacheFolders: [URL] { Cache.allCases.map(\.url) }

    /// The conversation itself, plus the animated original of a picture a message went out with:
    /// the engine keeps only a still, so that copy is the only one there is.
    static var conversationFolders: [URL] {
        [dshHome.appendingPathComponent("attachments", isDirectory: true),
         dshHome.appendingPathComponent("sessions", isDirectory: true),
         cachesRoot.appendingPathComponent("sent-animations", isDirectory: true)]
    }

    /// The stored blobs of every attachment, two levels of content-addressed folders.
    static var attachmentsRoot: URL {
        dshHome.appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("objects", isDirectory: true)
    }

    /// One folder per workspace, one per session inside it.
    static var sessionsRoot: URL {
        dshHome.appendingPathComponent("sessions", isDirectory: true)
    }

    static var cachesRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    private static var dshHome: URL { EnginePaths.dshHome }

    private static var requestImagesFolder: URL {
        dshHome.appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent("request-images", isDirectory: true)
    }

    // MARK: Sizes

    /// Allocated bytes under the folders.
    nonisolated static func size(of folders: [URL]) async -> Int64 {
        var total: Int64 = 0
        for folder in folders { total += await size(of: folder) }
        return total
    }

    nonisolated static func size(of folder: URL) async -> Int64 {
        await Task.detached(priority: .utility) {
            guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
            var total: Int64 = 0
            while let file = walker.nextObject() as? URL {
                total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
            }
            return total
        }.value
    }

    /// Removes what is inside, not the folder itself: the caches write into it again.
    nonisolated static func empty(_ folder: URL) async {
        await Task.detached(priority: .utility) {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files { try? FileManager.default.removeItem(at: file) }
        }.value
    }

    /// The phone's own capacity, not the app's.
    nonisolated static func deviceSpace() -> (total: Int64, free: Int64) {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return (Int64(values?.volumeTotalCapacity ?? 0), values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    nonisolated static func text(_ bytes: Int64) -> String {
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: What takes the room

    /// One stored attachment: the blob has no file name of its own, so the type is read from the
    /// bytes and the id stands in for a name.
    struct StoredAttachment: Identifiable, Sendable {
        enum Kind: Sendable {
            case image, animation, document, archive, file

            var title: LocalizedStringKey {
                switch self {
                case .image: "图片"
                case .animation: "动图"
                case .document: "文档"
                case .archive: "压缩包"
                case .file: "文件"
                }
            }

            var symbol: String {
                switch self {
                case .image: "photo"
                case .animation: "square.stack.3d.down.right"
                case .document: "doc.text"
                case .archive: "archivebox"
                case .file: "doc"
                }
            }
        }

        let id: String
        let name: String
        let size: Int64
        let kind: Kind

        /// Every attachment on this phone, biggest first.
        static func scan() async -> [StoredAttachment] {
            await Task.detached(priority: .utility) {
                let manager = FileManager.default
                guard let buckets = try? manager.contentsOfDirectory(at: StorageFootprint.attachmentsRoot, includingPropertiesForKeys: nil) else { return [] }
                var found: [StoredAttachment] = []
                for bucket in buckets {
                    guard let objects = try? manager.contentsOfDirectory(at: bucket, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { continue }
                    for object in objects {
                        let size = Int64((try? object.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
                        found.append(StoredAttachment(id: object.path, name: object.lastPathComponent, size: size, kind: kind(of: object)))
                    }
                }
                return found.sorted { $0.size > $1.size }
            }.value
        }

        /// The first bytes say what it is; the store keeps no extension.
        private static func kind(of url: URL) -> Kind {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return .file }
            defer { try? handle.close() }
            let head = (try? handle.read(upToCount: 12)) ?? Data()
            if head.starts(with: [0xFF, 0xD8, 0xFF]) { return .image }
            if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return .image }
            if head.starts(with: Array("GIF8".utf8)) { return .animation }
            if head.starts(with: Array("%PDF".utf8)) { return .document }
            if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return .archive }
            return .file
        }
    }

    /// One session's record on disk.
    struct StoredSession: Identifiable, Sendable {
        let id: String
        let size: Int64
    }

    /// Every session's record file, per workspace folder.
    static func sessionSizes() async -> [StoredSession] {
        await Task.detached(priority: .utility) {
            let manager = FileManager.default
            guard let workspaces = try? manager.contentsOfDirectory(at: StorageFootprint.sessionsRoot, includingPropertiesForKeys: nil) else { return [] }
            var found: [String: Int64] = [:]
            for workspace in workspaces {
                guard let sessions = try? manager.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil) else { continue }
                for session in sessions {
                    let file = session.appendingPathComponent("session.v4.jsonl.zstd")
                    guard let size = (try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize else { continue }
                    found[session.lastPathComponent] = Int64(size)
                }
            }
            return found.map { StoredSession(id: $0.key, size: $0.value) }.sorted { $0.size > $1.size }
        }.value
    }
}
