import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Only a user-selected directory's immediate children are eligible. Never
/// recurse into a decompressed backup or choose the newest of several ZIPs.
enum RecoveryImport {
    enum Issue: Error { case missing, multiple }

    struct Receipt: Sendable {
        let name: String
        let modified: Date?
        let fingerprint: Fingerprint
    }

    struct Fingerprint: Sendable, Equatable {
        let bytes: Int
        let sha256: String?

        var label: String {
            let size = "\(bytes) B"
            guard let sha256 else { return size }
            return size + " · SHA-256 " + sha256.prefix(16) + "…"
        }
    }

    static func singleZIP(in directory: URL) throws -> URL {
        let fm = FileManager.default
        guard directory.isFileURL,
              try fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw FishArchive.Failure.access }
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [], options: .skipsHiddenFiles)
        var match: URL?
        for file in files where !file.lastPathComponent.hasPrefix(".") && file.pathExtension.lowercased() == "zip" {
            try Task.checkCancellation()
            guard try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular else {
                throw FishArchive.Failure.access
            }
            guard match == nil else { throw Issue.multiple }
            match = file
        }
        guard let match else { throw Issue.missing }
        return match
    }

    /// Keep the scoped/provider URL alive only for this bounded copy. Open
    /// the actual file without following links, even if the listing changed.
    @discardableResult
    static func copy(_ source: URL, to dest: URL, check: () throws -> Void = {}) throws -> Fingerprint {
        guard source.isFileURL, dest.isFileURL else { throw FishArchive.Failure.access }
        let fd = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw FishArchive.Failure.access }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw FishArchive.Failure.access
        }
        guard info.st_size <= FishArchive.byteLimit else { throw FishArchive.Failure.limit }
        let outputFD = open(dest.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard outputFD >= 0 else { throw FishArchive.Failure.access }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        var finished = false
        defer {
            try? output.close()
            if !finished { try? FileManager.default.removeItem(at: dest) }
        }
        // Hash the bytes already flowing through the bounded copy. No second
        // read from the provider and no receipt in logs or preferences.
        #if canImport(CryptoKit)
        var hash = SHA256()
        #endif
        var written = 0
        while let part = try input.read(upToCount: FishArchive.blockSize), !part.isEmpty {
            try Task.checkCancellation()
            try check()
            written += part.count
            guard written <= FishArchive.byteLimit else { throw FishArchive.Failure.limit }
            try output.write(contentsOf: part)
            #if canImport(CryptoKit)
            hash.update(data: part)
            #endif
        }
        guard written == info.st_size else { throw FishArchive.Failure.access }
        try output.synchronize()
        try output.close()
        finished = true
        #if canImport(CryptoKit)
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return Fingerprint(bytes: written, sha256: digest)
        #else
        return Fingerprint(bytes: written, sha256: nil)
        #endif
    }
}
