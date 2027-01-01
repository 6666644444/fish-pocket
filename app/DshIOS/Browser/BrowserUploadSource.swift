import Foundation

/// Save identity before the first WebKit interaction. URL resource values
/// can be cached even after a path has been replaced by another file.
struct BrowserUploadSource: Equatable, Sendable {
    let url: URL
    let size: Int
    private let modified: Date
    private let device: UInt64
    private let inode: UInt64

    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let count = attributes[.size] as? NSNumber, count.intValue >= 0,
              let time = attributes[.modificationDate] as? Date,
              let volume = attributes[.systemNumber] as? NSNumber,
              let number = attributes[.systemFileNumber] as? NSNumber,
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        self.url = url
        size = count.intValue
        modified = time
        device = volume.uint64Value
        inode = number.uint64Value
    }

    var unchanged: Bool { Self(url) == self }
}

/// Keep disk reads and Base64 conversion off the main actor. At most one
/// chunk can be outstanding while the isolated WebKit world consumes it.
actor BrowserUploadReader {
    private let source: BrowserUploadSource
    private var handle: FileHandle?
    private var remaining: Int
    private var finished = false
    enum Failure: Error { case changed }

    init(_ source: BrowserUploadSource) {
        self.source = source
        remaining = source.size
    }

    deinit { try? handle?.close() }

    func next() throws -> String? {
        try Task.checkCancellation()
        guard !finished else { return nil }
        guard source.unchanged else { throw Failure.changed }
        if handle == nil { handle = try FileHandle(forReadingFrom: source.url) }
        guard let handle, source.unchanged else { throw Failure.changed }
        guard let part = try handle.read(upToCount: 3_000_000), !part.isEmpty else {
            try handle.close()
            self.handle = nil
            finished = true
            guard remaining == 0, source.unchanged else { throw Failure.changed }
            return nil
        }
        try Task.checkCancellation()
        guard part.count <= remaining else { throw Failure.changed }
        remaining -= part.count
        return part.base64EncodedString()
    }
}

/// WebKit's open-panel callback runs outside the originating Swift task.
/// Its own Task.isCancelled cannot tell whether the caller has gone away.
final class BrowserUploadPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        open = false
    }

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard open else { return false }
        open = false
        return true
    }
}
