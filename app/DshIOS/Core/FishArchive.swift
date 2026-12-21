import Foundation
import zlib

/// Bounded ZIP32. Store new files without a second compression pass. Recovery
/// archives from desktop tools can also use raw DEFLATE and data descriptors.
enum FishArchive {
    static let byteLimit = 4_000_000_000
    static let entryLimit = 60_000
    static let blockSize = 128 * 1024
    static let home = "root/home/dsh/.dsh"

    enum Failure: Error { case invalid, limit, database, busy, folder, access }

    struct Entry {
        let name: String
        let directory: Bool
        let executable: Bool
        let method: Int
        let size: Int
        let stored: Int
        let crc: Int
        let offset: Int
    }

    private static func checksum(_ data: Data, _ previous: Int) -> Int {
        data.withUnsafeBytes { bytes in
            Int(crc32(uLong(previous), bytes.bindMemory(to: Bytef.self).baseAddress, uInt(bytes.count)))
        }
    }

    private static func read(_ input: FileHandle, _ size: Int) throws -> Data {
        if size == 0 { return Data() }
        guard let d = try input.read(upToCount: size), d.count == size else { throw Failure.invalid }
        return d
    }

    static func checkName(_ raw: String) throws {
        // Filesystems split bytes, even if the following character is a combining mark.
        let parts = raw.utf8.split(separator: 0x2f, omittingEmptySubsequences: false)
        guard !raw.isEmpty, raw.utf8.count <= 1024, !raw.utf8.contains(0x5c), !raw.utf8.contains(0x3a),
              raw.rangeOfCharacter(from: .controlCharacters) == nil, parts.count <= 100,
              parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) &&
                  !$0.elementsEqual("..".utf8) && $0.count <= 255 }) else {
            throw Failure.invalid
        }
    }

    private static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Reject conflicting names before extracting any bytes. Never turn an
    /// archive's permissions into symlinks, devices, or set-id files.
    static func entries(_ input: FileHandle) throws -> [Entry] {
        let length = try input.seekToEnd()
        guard length >= 22 else { throw Failure.invalid }
        guard length <= byteLimit else { throw Failure.limit }
        let tailSize = min(65557, Int(length))
        try input.seek(toOffset: length - UInt64(tailSize))
        let tail = try read(input, tailSize)
        guard let footer = stride(from: tailSize - 22, through: 0, by: -1).first(where: {
            tail.u32($0) == 0x06054b50 && $0 + 22 + tail.u16($0 + 20) == tailSize
        }) else { throw Failure.invalid }
        let count = tail.u16(footer + 10)
        let index = tail.u32(footer + 16)
        guard count > 0, count <= entryLimit, tail.u32(footer + 4) == 0,
              tail.u16(footer + 8) == count, index + tail.u32(footer + 12) == Int(length) - tailSize + footer
        else { throw Failure.invalid }
        try input.seek(toOffset: UInt64(index))
        var records: [Entry] = []
        var total = 0, names = Set<String>(), files = Set<String>()
        var prefix: Bool?
        var hasHome = false
        for _ in 0..<count {
            try Task.checkCancellation()
            let c = try read(input, 46)
            let flags = c.u16(8), method = c.u16(10), size = c.u32(24), stored = c.u32(20)
            let nameSize = c.u16(28), attr = c.u32(38), mode = attr >> 16, offset = c.u32(42)
            guard c.u32(0) == 0x02014b50, c.u16(34) == 0, flags & ~0x80e == 0,
                  method == 0 || method == 8, method != 0 || size == stored, (1...1025).contains(nameSize),
                  offset + 30 + nameSize + stored <= index, attr & 0x400 == 0 else { throw Failure.invalid }
            total += size
            guard total <= byteLimit else { throw Failure.limit }
            let nameBytes = try read(input, nameSize)
            guard var raw = String(data: nameBytes, encoding: .utf8) else { throw Failure.invalid }
            let directory = raw.hasSuffix("/")
            if directory { raw.removeLast() }
            try checkName(raw)
            let kind = mode & 0xf000
            guard kind == 0 || kind == (directory ? 0x4000 : 0x8000),
                  !directory || size == 0 else { throw Failure.invalid }
            let next = try input.offset() + UInt64(c.u16(30) + c.u16(32))
            try input.seek(toOffset: UInt64(offset))
            let local = try read(input, 30)
            guard local.u32(0) == 0x04034b50, local.u16(6) == flags, local.u16(8) == method,
                  local.u16(26) == nameSize, try read(input, nameSize) == nameBytes,
                  flags & 8 != 0 || (local.u32(14) == c.u32(16) && local.u32(18) == stored && local.u32(22) == size)
            else { throw Failure.invalid }
            let start = offset + 30 + nameSize + local.u16(28)
            guard start + stored <= index else { throw Failure.invalid }
            try input.seek(toOffset: next)
            if raw == "__MACOSX" || raw.hasPrefix("__MACOSX/") || raw == ".DS_Store" { continue }
            let wrapped = raw == "dsh-ios" || raw.hasPrefix("dsh-ios/")
            guard prefix == nil || prefix == wrapped else { throw Failure.invalid }
            prefix = wrapped
            if raw == "dsh-ios" {
                guard directory else { throw Failure.invalid }
                continue
            }
            let path = wrapped ? String(raw.dropFirst("dsh-ios/".count)) : raw
            let id = key(path)
            guard names.insert(id).inserted else { throw Failure.invalid }
            if !directory { files.insert(id) }
            if (path == home && directory) || path.hasPrefix(home + "/") { hasHome = true }
            records.append(Entry(name: path, directory: directory, executable: mode & 0o111 != 0,
                                 method: method, size: size, stored: stored, crc: c.u32(16), offset: start))
        }
        guard try input.offset() == length - UInt64(tailSize - footer), hasHome else { throw Failure.invalid }
        var end = 0
        var nodes = names
        for entry in records.sorted(by: { $0.offset < $1.offset }) {
            guard entry.offset >= end else { throw Failure.invalid }
            end = entry.offset + entry.stored
            var path = key(entry.name)
            while let slash = path.lastIndex(of: "/") {
                path.removeSubrange(slash...)
                guard !files.contains(path) else { throw Failure.invalid }
                nodes.insert(path)
                guard nodes.count <= entryLimit else { throw Failure.limit }
            }
        }
        return records
    }

    // Stream data through a bounded buffer, checking the actual output in
    // addition to central-directory sizes. Never ask a ZIP tool to create paths.
    private static func transfer(_ entry: Entry, from input: FileHandle, to output: FileHandle?) throws {
        try input.seek(toOffset: UInt64(entry.offset))
        var remaining = entry.stored, written = 0, crc = 0
        func emit(_ part: Data) throws {
            guard !part.isEmpty else { return }
            written += part.count
            guard written <= entry.size else { throw Failure.limit }
            crc = checksum(part, crc)
            try output?.write(contentsOf: part)
        }
        var stream = z_stream()
        let compressed = entry.method == 8
        if compressed {
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
            else { throw Failure.invalid }
        }
        defer { if compressed { inflateEnd(&stream) } }
        var ended = false
        var buffer = [UInt8](repeating: 0, count: compressed ? blockSize : 0)
        while remaining > 0 {
            try Task.checkCancellation()
            let data = try read(input, min(remaining, blockSize))
            remaining -= data.count
            if !compressed { try emit(data); continue }
            try data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(source.count)
                repeat {
                    try Task.checkCancellation()
                    let before = stream.avail_in
                    let status = buffer.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int32 in
                        stream.next_out = dst.bindMemory(to: Bytef.self).baseAddress
                        stream.avail_out = uInt(dst.count)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    let made = blockSize - Int(stream.avail_out)
                    if made > 0 { try emit(Data(buffer.prefix(made))) }
                    if status == Z_STREAM_END {
                        guard remaining == 0, stream.avail_in == 0 else { throw Failure.invalid }
                        ended = true
                        break
                    }
                    if status == Z_BUF_ERROR, before == 0, remaining > 0 { break }
                    guard status == Z_OK, made > 0 || stream.avail_in < before else { throw Failure.invalid }
                } while stream.avail_in > 0 || stream.avail_out == 0
            }
        }
        guard !compressed || ended, written == entry.size, crc == entry.crc else { throw Failure.invalid }
    }

    static func unpack(_ file: URL, into destination: URL? = nil) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let list = try entries(input)
        let fm = FileManager.default
        if let destination {
            guard !fm.fileExists(atPath: destination.path) else { throw Failure.invalid }
            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        }
        var success = false
        defer { if !success, let destination { try? fm.removeItem(at: destination) } }
        for item in list {
            try Task.checkCancellation()
            var handle: FileHandle?
            defer { try? handle?.close() }
            if let destination, MigrationFiles.include(item.name, directory: item.directory, importing: true) {
                let url = destination.appendingPathComponent(item.name, isDirectory: item.directory)
                guard url.standardizedFileURL.path.hasPrefix(destination.standardizedFileURL.path + "/") else { throw Failure.invalid }
                let parent = item.directory ? url : url.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                if !item.directory {
                    guard !fm.fileExists(atPath: url.path),
                          fm.createFile(atPath: url.path, contents: nil,
                                        attributes: [.posixPermissions: item.executable ? 0o700 : 0o600])
                    else { throw Failure.invalid }
                    handle = try FileHandle(forWritingTo: url)
                }
            }
            try transfer(item, from: input, to: handle)
            try handle?.close()
            handle = nil
        }
        if let destination { try MigrationFiles.validate(destination) }
        success = true
    }

    static func pack(_ root: URL, to file: URL) throws {
        let fm = FileManager.default
        let before = try MigrationFiles.observed(root)
        let sources = before.filter { MigrationFiles.include($0.name, directory: $0.directory, importing: false) }
        guard !fm.fileExists(atPath: file.path), fm.createFile(atPath: file.path, contents: nil) else { throw Failure.invalid }
        let out = try FileHandle(forWritingTo: file)
        var success = false
        defer {
            try? out.close()
            if !success { try? fm.removeItem(at: file) }
        }
        var central = Data()
        for item in sources {
            try Task.checkCancellation()
            let start = Int(try out.offset())
            let bytes = Data((item.name + (item.directory ? "/" : "")).utf8)
            var head = Data()
            head.word(20); head.word(0x800); head.word(0); head.word(0); head.word(33)
            var local = Data()
            local.long(0x04034b50); local.append(head)
            local.long(0); local.long(0); local.long(0)
            local.word(bytes.count); local.word(0); local.append(bytes)
            try out.write(contentsOf: local)
            var size = 0, crc = 0
            if !item.directory {
                try MigrationFiles.withSnapshot(item, root: root, work: file.deletingLastPathComponent()) { source in
                    let stream = try FileHandle(forReadingFrom: source)
                    defer { try? stream.close() }
                    while let block = try stream.read(upToCount: blockSize), !block.isEmpty {
                        try Task.checkCancellation()
                        size += block.count
                        guard start + size + local.count <= byteLimit else { throw Failure.limit }
                        crc = checksum(block, crc)
                        try out.write(contentsOf: block)
                    }
                }
            }
            let end = try out.offset()
            var stats = Data()
            stats.long(crc); stats.long(size); stats.long(size); stats.word(bytes.count); stats.word(0)
            try out.seek(toOffset: UInt64(start + 14))
            try out.write(contentsOf: stats)
            try out.seek(toOffset: end)
            central.long(0x02014b50); central.word(0x0314); central.append(head); central.append(stats)
            central.word(0); central.word(0); central.word(0)
            let mode = item.directory ? 0o40700 : (item.executable ? 0o100700 : 0o100600)
            central.long(mode << 16 | (item.directory ? 16 : 0))
            central.long(start); central.append(bytes)
            guard Int(end) + central.count + 22 <= byteLimit else { throw Failure.limit }
        }
        guard try MigrationFiles.observed(root) == before else { throw Failure.busy }
        let offset = Int(try out.offset())
        var footer = Data()
        footer.long(0x06054b50); footer.long(0); footer.word(sources.count); footer.word(sources.count)
        footer.long(central.count); footer.long(offset); footer.word(0)
        try out.write(contentsOf: central)
        try out.write(contentsOf: footer)
        try out.synchronize()
        try out.close()
        try unpack(file)
        success = true
    }
}

private extension Data {
    func u16(_ i: Int) -> Int { Int(self[i]) | (Int(self[i+1]) << 8) }
    func u32(_ i: Int) -> Int { u16(i) | (u16(i+2) << 16) }
    mutating func word(_ n: Int) {
        append(UInt8(truncatingIfNeeded: n))
        append(UInt8(truncatingIfNeeded: n >> 8))
    }
    mutating func long(_ n: Int) { word(n); word(n >> 16) }
}
