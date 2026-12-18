import Foundation

/// A snapshot may replace any part of an in-flight response. Commit only complete
/// input lines, retaining open lists, tables, code blocks and paragraphs in Parser.
/// A speculative copy resolves the editable tail using the same rules as history.
final class MarkdownStreamParser {
    private var source = ""
    private var result: [MarkdownBlock] = []
    private var parser = MarkdownBlock.Parser()
    private var committedBytes = 0

    /// UTF-8 bytes submitted for Markdown parsing, including reconsidered tails.
    /// This does not count byte-prefix verification, value copies or UI layout.
    private(set) var parsedByteCount = 0

    func blocks(for text: String) -> [MarkdownBlock] {
        // String equality is canonically equivalent. Offsets require exact UTF-8
        // equality, even when a provider normalizes a previously streamed accent.
        if text.utf8.count == source.utf8.count && text.utf8.elementsEqual(source.utf8) { return result }
        if committedBytes > 0 && !text.utf8.prefix(committedBytes).elementsEqual(source.utf8.prefix(committedBytes)) {
            parser = MarkdownBlock.Parser()
            committedBytes = 0
        }
        source = text
        result = []
        let tail = String(decoding: text.utf8.dropFirst(committedBytes), as: UTF8.self)
        parsedByteCount += tail.utf8.count
        let raw = MarkdownBlock.splitLines(tail)
        let endings = MarkdownBlock.splitLineEndings(tail)
        // Keep the trailing empty line. A fence closed before it is no longer at EOF.
        let input = raw.map { String($0) }
        var complete = input.dropLast()
        parser.consume(&complete, original: raw, endings: endings, final: false)
        let next = complete.startIndex
        if next > 0 {
            committedBytes += tail.utf8.distance(from: tail.utf8.startIndex, to: raw[next].startIndex)
        }

        var preview = parser
        var pending = input[next...]
        preview.consume(&pending, original: raw, endings: endings, final: true)
        result = preview.blocks
        return result
    }

    func reset() {
        source = ""
        result = []
        parser = MarkdownBlock.Parser()
        committedBytes = 0
        parsedByteCount = 0
    }
}
