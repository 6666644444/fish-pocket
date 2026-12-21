import Foundation

/// A read-only view of selected OOXML parts. No paths from the archive are
/// opened on disk, and relationship targets never become system URLs.
final class OfficePackage {
    enum Failure: Error { case invalid, limit }
    static let fileLimit = 32 * 1024 * 1024
    private struct Part {
        let offset, compressed, size, method, crc: Int
    }
    private let bytes: Data
    private var entries: [String: Part] = [:]
    private var remaining = 24 * 1024 * 1024

    init(_ source: Data) throws {
        guard (22...Self.fileLimit).contains(source.count) else { throw Failure.limit }
        let data = Data(source)
        bytes = data
        func u16(_ i: Int) -> Int { Int(data[i]) | Int(data[i+1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i+2) << 16 }
        let offsets = stride(from: data.count-22, through: max(0, data.count-65557), by: -1)
        guard let end = offsets.first(where: { u32($0) == 0x06054b50 && $0+22+u16($0+20) == data.count }),
              u32(end+4) == 0, u16(end+8) == u16(end+10),
              (1...4096).contains(u16(end+10)), u32(end+16)+u32(end+12) == end else { throw Failure.invalid }
        let start = u32(end+16)
        var cursor = start
        for _ in 0..<u16(end+10) {
            try Task.checkCancellation()
            guard cursor+46 <= end, u32(cursor) == 0x02014b50 else { throw Failure.invalid }
            let length = u16(cursor+28), nameStart = cursor+46
            let next = nameStart+length+u16(cursor+30)+u16(cursor+32)
            let local = u32(cursor+42), method = u16(cursor+10), flags = u16(cursor+8)
            guard next <= end, (1...512).contains(length), u16(cursor+34) == 0, flags & 1 == 0,
                  local+30 <= start, u32(local) == 0x04034b50, u16(local+6) == flags,
                  u16(local+8) == method, u16(local+26) == length,
                  local+30+length <= start else { throw Failure.invalid }
            let nameBytes = data[nameStart..<(nameStart+length)]
            guard data[(local+30)..<(local+30+length)].elementsEqual(nameBytes),
                  let name = String(data: nameBytes, encoding: .utf8),
                  !name.hasPrefix("/"), !name.contains("\\"), !name.contains(":"),
                  !name.contains("\0"), !name.split(separator: "/").contains(".."),
                  entries[name] == nil else { throw Failure.invalid }
            let offset = local+30+length+u16(local+28)
            let compressed = u32(cursor+20)
            guard offset+compressed <= start else { throw Failure.invalid }
            entries[name] = Part(offset: offset, compressed: compressed,
                                 size: u32(cursor+24), method: method, crc: u32(cursor+16))
            cursor = next
        }
        guard cursor == end else { throw Failure.invalid }
    }

    private static let table: [UInt32] = (0..<256).map { index in
        var n = UInt32(index)
        for _ in 0..<8 { n = (n >> 1) ^ (n & 1 == 1 ? 0xedb88320 : 0) }
        return n
    }

    static func checksum(_ data: Data) -> UInt32 {
        var value = UInt32.max
        for byte in data { value = table[Int((value ^ UInt32(byte)) & 255)] ^ (value >> 8) }
        return ~value
    }

    func contains(_ name: String) -> Bool { entries[name] != nil }

    func part(_ name: String) throws -> Data {
        try Task.checkCancellation()
        guard let item = entries[name], item.compressed > 0, item.size > 0,
              item.size <= min(remaining, 4 * 1024 * 1024), item.compressed <= 5 * 1024 * 1024,
              item.size <= max(65536, item.compressed * 300) else { throw Failure.limit }
        remaining -= item.size
        let raw = bytes.subdata(in: item.offset..<(item.offset+item.compressed))
        let output: Data
        switch item.method {
        case 0 where raw.count == item.size: output = raw
        case 8:
            guard let value = KnowledgeFiles.inflateRawDeflate(raw, expectedSize: item.size)
            else { throw Failure.invalid }
            output = value
        default: throw Failure.invalid
        }
        guard Int(Self.checksum(output)) == item.crc else { throw Failure.invalid }
        return output
    }

    func xml(_ name: String) throws -> OfficeElement {
        try OfficeXML.read(part(name))
    }

    func relationships(for part: String, type: String) throws -> [String: String] {
        var base = part.split(separator: "/").map(String.init)
        let file = base.removeLast()
        let path = (base + ["_rels", file + ".rels"]).joined(separator: "/")
        guard contains(path) else { return [:] }
        var result: [String: String] = [:]
        for rel in try xml(path).children where rel.name == "Relationship" {
            guard rel.attr["Type"]?.hasSuffix("/" + type) == true,
                  (rel.attr["TargetMode"] ?? "Internal") == "Internal",
                  let id = rel.attr["Id"], let target = rel.attr["Target"],
                  target.utf8.count <= 512, !target.contains(":"), !target.contains("\\") else { continue }
            var components = target.hasPrefix("/") ? [] : base
            for segment in target.split(separator: "/") where segment != "." {
                if segment == ".." {
                    guard !components.isEmpty else { throw Failure.invalid }
                    components.removeLast()
                } else { components.append(String(segment)) }
            }
            let name = components.joined(separator: "/")
            guard result[id] == nil else { throw Failure.invalid }
            guard contains(name) else { continue }
            result[id] = name
        }
        return result
    }
}

final class OfficeElement {
    let name: String
    let attr: [String: String]
    var text = ""
    var children: [OfficeElement] = []
    init(_ name: String, _ attrs: [String: String]) {
        self.name = name
        attr = attrs
    }
    func child(_ tag: String) -> OfficeElement? { children.first { $0.name == tag } }
    func all(_ tag: String) -> [OfficeElement] {
        var found: [OfficeElement] = []
        func visit(_ node: OfficeElement) {
            if node.name == tag { found.append(node) }
            else { for item in node.children { visit(item) } }
        }
        visit(self)
        return found
    }
}

private final class OfficeXML: NSObject, XMLParserDelegate {
    private var stack = [OfficeElement("root", [:])]
    private var count = 0
    static func read(_ data: Data) throws -> OfficeElement {
        // Accept UTF-8 parts only. Never resolve declarations, local files or network resources.
        guard !data.contains(0), let source = String(data: data, encoding: .utf8),
              !source.contains("<!DOCTYPE"), !source.contains("<!ENTITY") else { throw OfficePackage.Failure.invalid }
        let reader = OfficeXML()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse(), reader.stack.count == 1, let root = reader.stack[0].children.first
        else { throw OfficePackage.Failure.invalid }
        return root
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        count += 1
        guard count <= 60000, stack.count <= 48, attributeDict.count <= 128, !Task.isCancelled
        else { parser.abortParsing(); return }
        let element = OfficeElement(elementName.components(separatedBy: ":").last ?? elementName, attributeDict)
        stack.last?.children.append(element)
        stack.append(element)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text.append(string) }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        stack.last?.text.append(String(decoding: CDATABlock, as: UTF8.self))
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        if stack.count > 1 { stack.removeLast() }
    }
}
