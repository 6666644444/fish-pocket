import Foundation

@main
enum BrowserUploadSourceTests {
    static func main() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("data")
        precondition(BrowserUploadSource(dir) == nil && BrowserUploadSource(file) == nil)
        let bytes = Data(repeating: 0x61, count: 6_000_001)
        try bytes.write(to: file)
        let original = BrowserUploadSource(file)!
        let reader = BrowserUploadReader(original)
        var decoded = Data()
        var sizes = [Int]()
        while let chunk = try await reader.next() {
            sizes.append(chunk.utf8.count)
            decoded.append(Data(base64Encoded: chunk)!)
        }
        precondition(decoded == bytes && sizes == [4_000_000, 4_000_000, 4])
        let end = try await reader.next()
        precondition(end == nil)
        let interrupted = BrowserUploadReader(original)
        _ = try await interrupted.next()
        let modified = try fm.attributesOfItem(atPath: file.path)[.modificationDate]!
        try Data(repeating: 0x62, count: bytes.count).write(to: file, options: .atomic)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        precondition(!original.unchanged)
        do {
            _ = try await interrupted.next()
            preconditionFailure("A replaced file must not finish an upload.")
        } catch BrowserUploadReader.Failure.changed {}
        try Data().write(to: file)
        let empty = BrowserUploadReader(BrowserUploadSource(file)!)
        let noData = try await empty.next()
        precondition(noData == nil)
        let cancelled = BrowserUploadPermit()
        cancelled.cancel()
        precondition(!cancelled.claim())
        let once = BrowserUploadPermit()
        precondition(once.claim() && !once.claim())
        print("Browser upload reader: size, replacement, empty file and cancellation passed")
    }
}
