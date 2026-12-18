import Foundation

enum MarkdownBlock: Equatable {
    struct Item: Equatable { var text: String; var indent: Int; var checked: Bool?; var number: Int? }
    case heading(Int, String)
    case paragraph(String)
    case list([Item], ordered: Bool)
    case quote(String)
    case code(String?, String)
    case intelligentLayout(String, closed: Bool, endsAtEOF: Bool, ordinal: Int)
    case table([[String]])
    case rule
    /// `$$ … $$` or `\[ … \]` on lines of its own.
    case math(String)

    // One scanner owns rendering, copying, speech and text-part repair. An example
    // wrapped in four backticks can include literal three-backtick card fences.
    private struct Fence {
        let marker: Character
        let width: Int
        let language: String
        var isLayout: Bool { language == IntelligentLayout.language }

        init?(_ trimmed: String) {
            guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
            let run = trimmed.prefix { $0 == first }
            guard run.count >= 3 else { return nil }
            let info = trimmed[run.endIndex...].trimmingCharacters(in: .whitespaces)
            guard first != "`" || !info.contains("`") else { return nil }
            marker = first
            width = run.count
            language = info
        }

        /// 0 is a malformed card terminator. Keep subsequent prose but never
        /// promote it to an interactive card. In code samples it is literal text.
        func closingWidth(_ trimmed: String) -> Int? {
            guard trimmed.first == marker else { return nil }
            let run = trimmed.prefix { $0 == marker }
            guard run.count >= width else { return nil }
            if run.endIndex == trimmed.endIndex { return run.count }
            return isLayout ? 0 : nil
        }
    }

    /// Replace presentation-only JSON in readable copies while preserving the surrounding
    /// Markdown. Never use this path for raw Markdown export or session history.
    static func replacingIntelligentLayouts(in source: String, transform: (String) -> String = { $0 }) -> String {
        guard source.contains(IntelligentLayout.language) else { return source }
        var output: [String] = []
        var fence: String?
        var layout = false
        var body: [String] = []
        for line in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let current = fence {
                if trimmed.hasPrefix(current) {
                    if layout {
                        if let summary = IntelligentLayout.cachedDecode(body.joined(separator: "\n"))?.fallback {
                            output.append(transform(summary))
                        }
                        body.removeAll(keepingCapacity: true)
                    } else { output.append(line) }
                    fence = nil
                    layout = false
                } else if layout { body.append(line) }
                else { output.append(line) }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                layout = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces) == IntelligentLayout.language
                if !layout { output.append(line) }
            } else { output.append(line) }
        }
        if layout, let summary = IntelligentLayout.cachedDecode(body.joined(separator: "\n"))?.fallback {
            output.append(transform(summary))
        }
        return output.joined(separator: "\n")
    }

    static func replacingIntelligentLayoutsForSpeech(in source: String) -> String {
        replacingIntelligentLayouts(in: source) {
            $0.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "~", with: "")
        }
    }

    /// `![alt](path)` naming a file, as the engine's prompt tells the model to show one.
    case image(alt: String, destination: String)

    /// DSH keeps a text part per stream index, but one fenced card can span several.
    /// Only the display projection changes: the original indices remain the IDs of
    /// unrelated blocks. Never combine messages, tools, reasoning or different
    /// response items/phases (including opaque pi-ai replay signatures).
    static func assistantDisplayParts(_ message: JSON) -> [JSON] {
        let parts = message["content"].array
        guard parts.count > 1, parts.count <= 1024,
              message["role"].isNull || message["role"].string == "assistant",
              message["source"]["kind"].isNull || message["source"]["kind"].string == "model" else { return parts }
        let replay = message["source"]["replayState"]
        let metadata = replay["blocks"].array
        guard replay.isNull || metadata.count == parts.count else { return parts }

        // Bound both the repair scan and the check across all resulting display parts.
        var remainingBytes = 64 * 1024
        for part in parts where part["type"].string == "text" {
            let bytes = part["text"].string?.utf8.count ?? 0
            guard bytes <= remainingBytes else { return parts }
            remainingBytes -= bytes
        }
        var display = parts
        var projected = false
        var start = 0
        while start < parts.count {
            var end = start + 1
            defer { start = end }
            guard parts[start]["type"].string == "text", parts[start]["text"].string != nil,
                  replay.isNull || metadata[start]["type"].string == "text" else { continue }
            let identity = parts[start].object.filter { $0.key != "text" }
            while end < parts.count, parts[end]["text"].string != nil,
                  parts[end].object.filter({ $0.key != "text" }) == identity,
                  replay.isNull || metadata[end] == metadata[start] { end += 1 }
            guard end > start + 1 else { continue }
            let run = parts[start..<end].compactMap { $0["text"].string }
            let source = run.joined()
            guard source.contains(IntelligentLayout.language) else { continue }

            // Use the Markdown parser's own fence rules, including outer fences.
            // Keep byte offsets in the original, unnormalized text (also for CRLF).
            let bytes = Array(source.utf8)
            var starts = [0]
            for (i, byte) in bytes.enumerated() where byte == 10 { starts.append(i + 1) }
            func delimiter(_ line: Int) -> Int? {
                guard starts.indices.contains(line) else { return nil }
                return bytes[starts[line]...].firstIndex { $0 == UInt8(ascii: "`") || $0 == UInt8(ascii: "~") }
            }
            var original = [0]
            for text in run { original.append((original.last ?? 0) + text.utf8.count) }
            var cuts = original
            let combined = parse(source) { first, last in
                guard let open = delimiter(first), let close = delimiter(last), open < close else { return }
                // Slide only interior cuts to the closing delimiter. A second card or
                // trailing prose in the same part keeps its original block identity.
                let after = close + 3
                guard let end = original.first(where: { $0 >= after }) else { return }
                let onlySpacing = bytes[after..<end].allSatisfy { $0 == 32 || $0 == 9 || $0 == 13 || $0 == 10 }
                for i in original.indices where open < original[i] && original[i] < after {
                    cuts[i] = onlySpacing ? end : after
                }
            }
            guard cuts != original else { continue }
            // A split cannot reset the ordinal budget for the rest of this text.
            guard layoutCount(combined) <= IntelligentLayout.cardLimit else { return parts }
            projected = true
            for i in run.indices where cuts[i] != original[i] || cuts[i + 1] != original[i + 1] {
                let range = cuts[i]..<cuts[i + 1]
                var part = parts[start + i].object
                part["text"] = .string(String(decoding: bytes[range], as: UTF8.self))
                display[start + i] = range.isEmpty ? .null : .object(part)
            }
        }
        guard projected else { return parts }
        var remainingCards = IntelligentLayout.cardLimit
        for part in display where part["type"].string == "text" {
            guard let text = part["text"].string, text.contains(IntelligentLayout.language) else { continue }
            // Other boundaries (including tools or provider phases) still have their
            // own Markdown views. Never admit extra card slots by moving a cut.
            remainingCards -= layoutCount(parse(text))
            guard remainingCards >= 0 else { return parts }
        }
        return display
    }

    private static func layoutCount(_ blocks: [MarkdownBlock]) -> Int {
        blocks.reduce(into: 0) { count, block in
            // Match ordinal accounting: malformed or unclosed fences also use a slot.
            if case .intelligentLayout = block { count += 1 }
        }
    }

    static func parse(_ source: String) -> [MarkdownBlock] {
        parse(source, onLayout: nil)
    }

    private static func parse(_ source: String, onLayout: ((Int, Int) -> Void)?) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")[...]
        var paragraph: [String] = []
        var layoutCount = 0

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }

        while let line = lines.first {
            lines = lines.dropFirst()
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix(3))
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                let firstLine = lines.startIndex - 1
                let isLayout = language == IntelligentLayout.language
                var closed = false
                while let next = lines.first {
                    lines = lines.dropFirst()
                    let candidate = next.trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix(fence) {
                        // Treat a malformed close as a boundary, never as an interactive card.
                        closed = !isLayout || candidate == fence
                        break
                    }
                    code.append(next)
                }
                let body = code.joined(separator: "\n")
                if isLayout {
                    if closed, layoutCount < IntelligentLayout.cardLimit { onLayout?(firstLine, lines.startIndex - 1) }
                    blocks.append(.intelligentLayout(body, closed: closed, endsAtEOF: lines.isEmpty, ordinal: layoutCount))
                    layoutCount += 1
                } else {
                    blocks.append(.code(language.isEmpty ? nil : language, body))
                }
            } else if trimmed.isEmpty {
                flush()
            } else if let latex = MathSyntax.displayBlock(trimmed, &lines) {
                flush()
                blocks.append(.math(latex))
            } else if let hashes = trimmed.firstIndex(where: { $0 != "#" }), trimmed.hasPrefix("#"), trimmed[hashes] == " ", trimmed.distance(from: trimmed.startIndex, to: hashes) <= 6 {
                flush()
                blocks.append(.heading(trimmed.distance(from: trimmed.startIndex, to: hashes), String(trimmed[hashes...]).trimmingCharacters(in: .whitespaces)))
            } else if ["---", "***", "___"].contains(trimmed) {
                flush()
                blocks.append(.rule)
            } else if trimmed.hasPrefix(">") {
                flush()
                var quote = [String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)]
                while let next = lines.first, next.trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    lines = lines.dropFirst()
                    quote.append(String(next.trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                }
                blocks.append(.quote(quote.joined(separator: "\n")))
            } else if trimmed.hasPrefix("|"), let next = lines.first, next.contains("---") && next.contains("|") {
                flush()
                lines = lines.dropFirst()
                var rows = [cells(trimmed)]
                while let row = lines.first, row.trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    lines = lines.dropFirst()
                    rows.append(cells(row))
                }
                blocks.append(.table(rows))
            } else if let item = listItem(line) {
                flush()
                var items = [item.item]
                let ordered = item.ordered
                while let next = lines.first, let more = listItem(next) {
                    lines = lines.dropFirst()
                    items.append(more.item)
                }
                blocks.append(.list(items, ordered: ordered))
            } else if line.contains("!["), let pieces = splitImages(line) {
                for piece in pieces {
                    if case .paragraph(let text) = piece { paragraph.append(text) } else { flush(); blocks.append(piece) }
                }
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return blocks
    }

    /// `![alt](path)`, `![alt](<path with spaces>)`, either with an optional "title".
    private static let imagePattern = try! NSRegularExpression(pattern: #"!\[([^\]\n]*)\]\(\s*(?:<([^>\n]+)>|([^()\s]+))(?:\s+"[^"\n]*")?\s*\)"#)

    /// A paragraph line cut at the file images in it: `.paragraph` for the text around
    /// them, `.image` for each. Nil when it has none. An image at a web address is left
    /// as text, so nothing is fetched just because a reply names a URL; so is one inside
    /// a code span, where the syntax is being quoted rather than used.
    private static func splitImages(_ line: String) -> [MarkdownBlock]? {
        let source = line as NSString
        var pieces: [MarkdownBlock] = []
        var cursor = 0
        for match in imagePattern.matches(in: line, range: NSRange(location: 0, length: source.length)) {
            let bracketed = match.range(at: 2)
            let destination = source.substring(with: bracketed.location != NSNotFound ? bracketed : match.range(at: 3))
            let scheme = destination.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression).map { destination[$0].lowercased() }
            guard scheme == nil || scheme == "file:",
                  source.substring(to: match.range.location).filter({ $0 == "`" }).count.isMultiple(of: 2) else { continue }
            let before = source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)).trimmingCharacters(in: .whitespaces)
            if !before.isEmpty { pieces.append(.paragraph(before)) }
            pieces.append(.image(alt: source.substring(with: match.range(at: 1)), destination: destination))
            cursor = match.range.location + match.range.length
        }
        guard cursor > 0 else { return nil }
        let rest = source.substring(from: cursor).trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { pieces.append(.paragraph(rest)) }
        return pieces
    }

    private static func cells(_ row: String) -> [String] {
        var parts = row.trimmingCharacters(in: .whitespaces).split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.first == "" { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    private static func listItem(_ line: String) -> (item: Item, ordered: Bool)? {
        let indent = line.prefix(while: { $0 == " " }).count / 2
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var rest: Substring
        var ordered = false
        var number: Int?
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            rest = trimmed.dropFirst(2)
        } else if let dot = trimmed.firstIndex(of: "."), trimmed[..<dot].allSatisfy(\.isNumber), !trimmed[..<dot].isEmpty,
                  trimmed.index(after: dot) < trimmed.endIndex, trimmed[trimmed.index(after: dot)] == " " {
            rest = trimmed[trimmed.index(dot, offsetBy: 2)...]
            ordered = true
            number = Int(trimmed[..<dot])
        } else {
            return nil
        }
        var checked: Bool?
        if rest.hasPrefix("[ ] ") { checked = false; rest = rest.dropFirst(4) }
        else if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") { checked = true; rest = rest.dropFirst(4) }
        return (Item(text: String(rest), indent: indent, checked: checked, number: number), ordered)
    }
}
