import Foundation

/// File policy shared by the Mini App catalog, working preview and published copy.
/// Inspect each existing component without following symbolic links. The engine's
/// host directory is the trust anchor; app-provided paths start below it.
enum MiniAppFiles {
    struct Item {
        let url: URL
        let isDirectory: Bool
    }

    static func directory(_ path: String, in root: URL) -> URL? {
        guard let item = item(path, in: root), item.isDirectory else { return nil }
        return item.url
    }

    static func regularFile(_ path: String, in root: URL) -> URL? {
        guard let item = item(path, in: root), !item.isDirectory else { return nil }
        return item.url
    }

    static func item(_ path: String, in root: URL) -> Item? {
        // File separators are bytes, even beside a combining mark in a filename.
        let bytes = path.utf8
        let components = bytes.split(separator: 0x2F)
        guard bytes.first != 0x2F, !bytes.contains(0), !bytes.contains(0x5C),
              !components.isEmpty, var current = node(root), current.isDirectory else { return nil }
        for part in components {
            let component = String(decoding: part, as: UTF8.self)
            guard current.isDirectory, component != ".", component != "..",
                  let next = node(current.url.appendingPathComponent(component, isDirectory: false)) else { return nil }
            current = next
        }
        return current
    }

    private static func node(_ url: URL) -> Item? {
        // Use a path without a trailing slash, including for directories. On POSIX a
        // trailing slash can cause a final symbolic link to be followed by a stat call.
        let bytes = url.path.utf8
        var units = bytes[bytes.startIndex..<bytes.endIndex]
        while units.count > 1, units.last == 0x2F { units = units.dropLast() }
        let path = String(decoding: units, as: UTF8.self)
        guard let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType,
              type == .typeDirectory || type == .typeRegular else { return nil }
        return Item(url: URL(fileURLWithPath: path, isDirectory: type == .typeDirectory), isDirectory: type == .typeDirectory)
    }
}
