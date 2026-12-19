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

    /// A Grid eagerly creates every cell, including empty ones. Limit the visible
    /// rectangle, keep the header on each page, and never slice the stored message.
    /// Very wide tables use a single text view instead of thousands of columns.
    struct TablePage {
        static let cellLimit = 256
        static let maxColumns = 64
        let columns: Int
        let count: Int
        let index: Int
        let rowIndices: [Int]

        init?(rows: [[String]], requested: Int) {
            guard let width = rows.first?.count, (1...Self.maxColumns).contains(width) else { return nil }
            let capacity = min(64, Self.cellLimit / width - 1)
            let dataCount = rows.count - 1
            let pages = max(1, (dataCount + capacity - 1) / capacity)
            let selected = min(max(0, requested), pages - 1)
            let first = 1 + selected * capacity
            columns = width
            count = pages
            index = selected
            rowIndices = [0] + Array(first..<min(rows.count, first + capacity))
        }
    }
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
            return isLayout || language == "schemaJson" ? 0 : nil
        }
    }

    /// The final parser also reports the original line span. Only the display
    /// projection can move cuts. The provider message remains byte-for-byte intact.
    struct FenceSpan {
        let first: Int
        let last: Int
        let language: String
        let body: String
        let closingWidth: Int?
        var closed: Bool { (closingWidth ?? 0) > 0 }
        var isLayout: Bool { language == IntelligentLayout.language }
    }

    /// Replace presentation-only JSON in readable copies while preserving the surrounding
    /// Markdown. Never use this path for raw Markdown export or session history.
    static func replacingIntelligentLayouts(in source: String, transform: (String) -> String = { $0 }) -> String {
        guard source.contains(IntelligentLayout.language) else { return source }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var output: [String] = []
        var cursor = 0
        _ = parseLines(lines) { span in
            // A readable copy must redact every layout fence, including malformed
            // and unfinished ones. The display parser keeps those cards inert and
            // may still have decoded a safe fallback, but their source can contain
            // credentials or other model-controlled JSON that must never reach
            // copying, sharing, search or speech.
            guard span.isLayout else { return }
            output.append(contentsOf: lines[cursor..<span.first])
            if let summary = IntelligentLayout.cachedDecode(span.body)?.fallback {
                output.append(transform(summary))
            }
            cursor = span.last + 1
        }
        guard cursor != 0 else { return source }
        output.append(contentsOf: lines[cursor...])
        return output.joined(separator: "\n")
    }

    /// Remove ordinary fenced code before speech. Markdown regexes cannot keep
    /// delimiter width and marker type paired, so use the same scanner as the
    /// renderer. Layout fences have already become their safe fallback text.
    static func removingFencedCodeForSpeech(in source: String) -> String {
        guard source.contains("```") || source.contains("~~~") else { return source }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var output: [String] = []
        var cursor = 0
        _ = parseLines(lines) { span in
            guard !span.isLayout else { return }
            output.append(contentsOf: lines[cursor..<span.first])
            cursor = span.last + 1
        }
        guard cursor != 0 else { return source }
        output.append(contentsOf: lines[cursor...])
        return output.joined(separator: "\n")
    }

    static func replacingIntelligentLayoutsForSpeech(in source: String,
                                                      transform: (String) -> String = { $0 }) -> String {
        replacingIntelligentLayouts(in: source) {
            transform($0.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "~", with: ""))
        }
    }

    /// `![alt](path)` naming a file, as the engine's prompt tells the model to show one.
    case image(alt: String, destination: String)

    /// text-delta lacks the provider item/phase signature carried by the durable
    /// message. Never manufacture a working card across delta indices. Redact only
    /// a fence that spans adjacent text parts until replay metadata can verify it.
    /// Keep any text after its close in the original part, without changing storage.
    static func liveDisplayText(_ fragments: [String]) -> [String] {
        guard fragments.count > 1, fragments.count <= 1024,
              fragments.reduce(0, { $0 + $1.utf8.count }) <= 64 * 1024 else { return fragments }
        let source = fragments.joined()
        guard source.contains(IntelligentLayout.language) else { return fragments }
        let bytes = Array(source.utf8)
        var lines = [0]
        for (i, b) in bytes.enumerated() where b == 10 { lines.append(i + 1) }
        var cuts = [0]
        for part in fragments { cuts.append(cuts.last! + part.utf8.count) }
        var edits: [Range<Int>] = []
        _ = parseLines(source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")) { span in
            guard span.isLayout else { return }
            let start = lines[span.first]
            let end = span.last + 1 < lines.count ? lines[span.last + 1] : bytes.count
            // A newline in the next part is not itself a split payload.
            var contentEnd = end
            if contentEnd > start, bytes[contentEnd - 1] == 10 { contentEnd -= 1 }
            if contentEnd > start, bytes[contentEnd - 1] == 13 { contentEnd -= 1 }
            guard let cut = cuts.firstIndex(where: { $0 > start }), cuts[cut] < contentEnd else { return }
            // The first part ends inside the fence. The renderer sees just an
            // unfinished opener there. A prefix, if present, retains its own identity.
            edits.append(start..<end)
        }
        guard !edits.isEmpty else { return fragments }
        var next = 0
        return fragments.indices.map { i in
            let start = cuts[i], end = cuts[i + 1]
            var cursor = start
            var visible = ""
            while next < edits.count, edits[next].lowerBound < end {
                let range = edits[next]
                if range.lowerBound >= start {
                    visible += String(decoding: bytes[cursor..<range.lowerBound], as: UTF8.self)
                    visible += "~~~firefly-view\n"
                }
                cursor = min(end, range.upperBound)
                guard range.upperBound <= end else { break }
                next += 1
            }
            visible += String(decoding: bytes[cursor..<end], as: UTF8.self)
            return visible
        }
    }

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
            guard source.contains(IntelligentLayout.language) || source.contains("schemaJson") else { continue }

            // Use the Markdown parser's own fence rules, including outer fences.
            // Keep byte offsets in the original, unnormalized text (also for CRLF).
            let bytes = Array(source.utf8)
            var starts = [0]
            for (i, byte) in bytes.enumerated() where byte == 10 { starts.append(i + 1) }
            func delimiter(_ line: Int) -> Int? {
                guard starts.indices.contains(line) else { return nil }
                let end = line + 1 < starts.count ? starts[line + 1] : bytes.count
                return bytes[starts[line]..<end].firstIndex { $0 == UInt8(ascii: "`") || $0 == UInt8(ascii: "~") }
            }
            var original = [0]
            for text in run { original.append((original.last ?? 0) + text.utf8.count) }
            var cuts = original
            var spans: [FenceSpan] = []
            let combined = parseLines(source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")) {
                spans.append($0)
            }
            // A complete example in its own text part would otherwise be parsed
            // again outside its enclosing code fence. Locate only such live starts,
            // without merging unrelated text or already-inert fragments.
            var standalone: [Int] = []
            if spans.contains(where: { !$0.isLayout && ($0.body.contains(IntelligentLayout.language) || $0.body.contains("schemaJson")) }) {
                for (i, text) in run.enumerated() where text.contains(IntelligentLayout.language) || text.contains("schemaJson") {
                    let fragment = Array(text.utf8)
                    var offsets = [0]
                    for (j, byte) in fragment.enumerated() where byte == 10 { offsets.append(j + 1) }
                    _ = parseLines(text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")) { span in
                        guard span.closed, span.isLayout || span.language == "schemaJson",
                              let marker = fragment[offsets[span.first]...].firstIndex(where: { $0 == 96 || $0 == 126 }) else { return }
                        standalone.append(original[i] + marker)
                    }
                }
            }
            var ordinal = 0
            for span in spans {
                defer { if span.isLayout { ordinal += 1 } }
                guard let open = delimiter(span.first) else { continue }
                let after: Int
                if span.closed, let close = delimiter(span.last), let width = span.closingWidth {
                    after = close + width
                } else {
                    after = span.last + 1 < starts.count ? starts[span.last + 1] : bytes.count
                }
                if span.isLayout {
                    guard span.closed, ordinal < IntelligentLayout.cardLimit else { continue }
                } else {
                    guard standalone.contains(where: { open < $0 && $0 < after }) else { continue }
                }
                // Slide only interior cuts to the actual closing delimiter. A second
                // card or trailing prose keeps its original block identity.
                guard let end = original.first(where: { $0 >= after }) else { continue }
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
        let raw = splitLines(source)
        return parseLines(raw.map { String($0) }, original: raw, endings: splitLineEndings(source))
    }

    static func splitLines(_ source: String) -> [Substring] {
        // Keep Foundation's established Character-boundary behavior. In
        // particular, a lone CR remains part of the line while CRLF is one
        // separator, matching the parser used before line-ending preservation.
        source.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
    }

    static func splitLineEndings(_ source: String) -> [String] {
        // Count separators by UTF-8 byte. This cannot normalize or split the
        // text and remains aligned with splitLines for Unicode prefixes.
        let bytes = Array(source.utf8)
        var endings: [String] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == 13, index + 1 < bytes.count, bytes[index + 1] == 10 {
                endings.append("\r\n")
                index += 2
            } else if bytes[index] == 10 {
                endings.append("\n")
                index += 1
            } else {
                index += 1
            }
        }
        endings.append("")
        return endings
    }

    private static func parseLines(_ input: [String], original: [Substring] = [], endings: [String] = [],
                                   onFence: (FenceSpan) -> Void = { _ in }) -> [MarkdownBlock] {
        var parser = Parser()
        var lines = input[...]
        parser.consume(&lines, original: original, endings: endings, final: true, onFence: onFence)
        return parser.blocks
    }

    /// Shared by history and streaming. A live parser consumes only terminated
    /// lines. Its copy resolves the speculative last line, table header and any
    /// display-math lookahead without committing those decisions to the next frame.
    struct Parser {
        private(set) var blocks: [MarkdownBlock] = []
        private var paragraph: String?
        private var quote: String?
        private var items: [Item] = []
        private var ordered = false
        private var rows: [[String]] = []
        private var literalTable: String?
        // Keep short streamed rows rectangular. Across the entire message never
        // synthesize more than a page of empty strings for sparse/malformed rows.
        private var paddingRemaining = TablePage.cellLimit
        private var fence: Fence?
        private var firstLine = 0
        private var code: String?
        private var ordinal = 0

        private mutating func flush() {
            if let paragraph { blocks.append(.paragraph(paragraph)); self.paragraph = nil }
            if let quote { blocks.append(.quote(quote)); self.quote = nil }
            if !items.isEmpty {
                blocks.append(.list(items, ordered: ordered))
                items = []
            }
            if !rows.isEmpty { blocks.append(.table(rows)); rows = [] }
            if let literalTable { blocks.append(.code("markdown", literalTable)); self.literalTable = nil }
        }

        private static func append(_ line: String, to text: inout String?) {
            if text == nil { text = line }
            else { text?.append("\n"); text?.append(line) }
        }

        private mutating func finishFence(_ current: Fence, width: Int?, last: Int, atEOF: Bool,
                                          onFence: (FenceSpan) -> Void) {
            let span = FenceSpan(first: firstLine, last: last, language: current.language,
                                 body: code ?? "", closingWidth: width)
            onFence(span)
            if current.isLayout {
                blocks.append(.intelligentLayout(span.body, closed: span.closed, endsAtEOF: atEOF, ordinal: ordinal))
                ordinal += 1
            } else {
                // GenUIView takes the language as permission to decode. An unfinished
                // or malformed legacy block is ordinary code even if its JSON parses.
                let inert = current.language.isEmpty || (current.language == "schemaJson" && !span.closed)
                blocks.append(.code(inert ? nil : current.language, span.body))
            }
            fence = nil
            code = nil
        }

        mutating func consume(_ lines: inout ArraySlice<String>, original: [Substring], endings: [String],
                              final: Bool,
                              onFence: (FenceSpan) -> Void = { _ in }) {
            // ArraySlice retains its original indices in both streaming passes. Only
            // literal tables need the exact terminator, including a final CRLF.
            func literalLine(_ line: String, _ index: Int) -> String {
                // Callers that only provide normalized lines (the display-projection
                // scanner) retain the historical newline separator behavior.
                guard endings.indices.contains(index) else { return line + "\n" }
                return line + endings[index]
            }
            while let line = lines.first {
                let index = lines.startIndex
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if let fence {
                    lines = lines.dropFirst()
                    if let width = fence.closingWidth(trimmed) {
                        finishFence(fence, width: width, last: index, atEOF: final && lines.isEmpty, onFence: onFence)
                    } else {
                        Self.append(line, to: &code)
                    }
                    continue
                }
                if literalTable != nil {
                    if MarkdownBlock.isRowCandidate(trimmed),
                       (trimmed.hasPrefix("|") || MarkdownBlock.scanCells(trimmed) > 1) {
                        literalTable?.append(literalLine(line, index))
                        lines = lines.dropFirst()
                        continue
                    }
                    flush()
                }
                if let header = rows.first,
                   let row = MarkdownBlock.tableRow(trimmed, columns: header.count, paddingRemaining: &paddingRemaining) {
                    rows.append(row)
                    lines = lines.dropFirst()
                    continue
                }
                if !items.isEmpty, let item = MarkdownBlock.listItem(line) {
                    items.append(item.item)
                    lines = lines.dropFirst()
                    continue
                }
                if quote != nil, trimmed.hasPrefix(">") {
                    Self.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces), to: &quote)
                    lines = lines.dropFirst()
                    continue
                }
                if !rows.isEmpty || !items.isEmpty || quote != nil { flush() }

                var following = lines.dropFirst()
                if let open = Fence(trimmed) {
                    flush()
                    fence = open
                    firstLine = index
                } else if trimmed.isEmpty {
                    flush()
                } else if let latex = MathSyntax.displayBlock(trimmed, &following) {
                    flush()
                    blocks.append(.math(latex))
                } else if !final && mayContinueMath(trimmed, following) {
                    return
                } else if trimmed.hasPrefix("#"), let end = trimmed.firstIndex(where: { $0 != "#" }),
                          trimmed[end] == " ", trimmed.distance(from: trimmed.startIndex, to: end) <= 6 {
                    flush()
                    blocks.append(.heading(trimmed.distance(from: trimmed.startIndex, to: end),
                                           String(trimmed[end...]).trimmingCharacters(in: .whitespaces)))
                } else if ["---", "***", "___"].contains(trimmed) {
                    flush()
                    blocks.append(.rule)
                } else if trimmed.hasPrefix(">") {
                    flush()
                    quote = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                } else if let item = MarkdownBlock.listItem(line) {
                    flush()
                    ordered = item.ordered
                    items = [item.item]
                } else if !final && following.isEmpty && trimmed.contains("|") {
                    // A separator on the next line can turn this paragraph into a table.
                    return
                } else if trimmed.contains("|"), let next = following.first,
                          let header = MarkdownBlock.tableHeader(trimmed, separator: next) {
                    flush()
                    following = following.dropFirst()
                    switch header {
                    case .grid(let labels): rows = [labels]
                    case .literal:
                        // Keep row text inert, including link and image syntax. Avoid
                        // allocating a rectangular grid or reformatting cell values.
                        literalTable = literalLine(line, index) + literalLine(next, index + 1)
                    }
                } else if line.contains("!["), let pieces = MarkdownBlock.splitImages(line) {
                    for piece in pieces {
                        if case .paragraph(let text) = piece { Self.append(text, to: &paragraph) }
                        else { flush(); blocks.append(piece) }
                    }
                } else {
                    Self.append(line, to: &paragraph)
                }
                lines = following
            }
            if final {
                if let fence {
                    finishFence(fence, width: nil, last: lines.endIndex - 1, atEOF: true, onFence: onFence)
                }
                flush()
            }
        }

        private func mayContinueMath(_ first: String, _ following: ArraySlice<String>) -> Bool {
            guard let close = first.hasPrefix("$$") ? "$$" : first.hasPrefix("\\[") ? "\\]" : nil,
                  !String(first.dropFirst(2)).contains(close) else { return false }
            return !following.contains { $0.contains(close) || $0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
    }

    /// `![alt](path)`, `![alt](<path with spaces>)`, either with an optional "title".
    private static let imagePattern = try! NSRegularExpression(pattern: #"!\[([^\]\n]*)\]\(\s*(?:<([^>\n]+)>|([^()\s]+))(?:\s+"[^"\n]*")?\s*\)"#)

    /// Opening a reply must never issue a request to an address supplied by a model.
    static func imageLink(_ raw: String) -> URL? {
        guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    /// Images at web addresses become explicit links, never eager loads.
    /// Code examples and non-web schemes do not trigger external navigation.
    private static func splitImages(_ line: String) -> [MarkdownBlock]? {
        let source = line as NSString
        var pieces: [MarkdownBlock] = []
        var cursor = 0
        for match in imagePattern.matches(in: line, range: NSRange(location: 0, length: source.length)) {
            let bracketed = match.range(at: 2)
            let destination = source.substring(with: bracketed.location != NSNotFound ? bracketed : match.range(at: 3))
            let scheme = destination.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression).map { destination[$0].lowercased() }
            guard scheme == nil || scheme == "file:" || imageLink(destination) != nil,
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

    private enum TableHeader {
        case grid([String])
        case literal
    }

    private static func tableHeader(_ line: String, separator: String) -> TableHeader? {
        guard separator.contains("|"), separator.contains("---") else { return nil }
        var labels: [String] = []
        let width = scanCells(line) { value in
            if labels.count < TablePage.maxColumns { labels.append(value) }
        }
        guard width > 0, width > 1 || line.hasPrefix("|") else { return nil }
        var valid = true
        let count = scanCells(separator.trimmingCharacters(in: .whitespaces)) { value in
            var marks = value[...]
            if marks.first == ":" { marks = marks.dropFirst() }
            if marks.last == ":" { marks = marks.dropLast() }
            if marks.count < 3 || !marks.allSatisfy({ $0 == "-" }) { valid = false }
        }
        guard valid, count == width else { return nil }
        return width > TablePage.maxColumns ? .literal : .grid(labels)
    }

    private static func isRowCandidate(_ line: String) -> Bool {
        line.contains("|") && !line.hasPrefix(">") && !line.hasPrefix("#") &&
            Fence(line) == nil && listItem(line) == nil
    }

    private static func tableRow(_ line: String, columns: Int, paddingRemaining: inout Int) -> [String]? {
        guard isRowCandidate(line) else { return nil }
        var row: [String] = []
        let count = scanCells(line) { value in
            if row.count < columns { row.append(value) }
            else { row[columns - 1].append(" | " + value) }
        }
        guard line.hasPrefix("|") || count > 1 else { return nil }
        // An incomplete row must not move earlier cells into another column. Avoid
        // multiplying the memory cost of a pathological, very wide header by every row.
        if row.count < columns && columns - row.count <= paddingRemaining {
            let fill = columns - row.count
            paddingRemaining -= fill
            row += Array(repeating: "", count: fill)
        }
        return row
    }

    /// Pipes in a code span and escaped pipes are data, not column boundaries.
    @discardableResult
    private static func scanCells(_ row: String, visit: (String) -> Void = { _ in }) -> Int {
        var count = 0
        var cell = ""
        var ticks = 0
        var remaining = row[...]
        if remaining.first == "|" { remaining = remaining.dropFirst() }
        while let char = remaining.first {
            remaining = remaining.dropFirst()
            if char == "\\", let next = remaining.first, next == "|" || next == "\\" || next == "`" {
                if next != "|" { cell.append(char) }
                cell.append(next)
                remaining = remaining.dropFirst()
            } else if char == "`" {
                let extra = remaining.prefix { $0 == "`" }
                let width = 1 + extra.count
                if ticks == 0 { ticks = width }
                else if ticks == width { ticks = 0 }
                cell.append(char)
                cell.append(contentsOf: extra)
                remaining = remaining[extra.endIndex...]
            } else if char == "|" && ticks == 0 {
                visit(cell.trimmingCharacters(in: .whitespaces))
                count += 1
                cell = ""
            } else {
                cell.append(char)
            }
        }
        if !cell.isEmpty {
            visit(cell.trimmingCharacters(in: .whitespaces))
            count += 1
        }
        return count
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
