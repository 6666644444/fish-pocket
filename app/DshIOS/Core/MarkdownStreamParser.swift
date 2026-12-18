import Foundation

/// Stable block parsing for a live assistant reply.
///
/// The parser keeps the last complete result and only replaces it after a new
/// snapshot has arrived. A partial fence remains an inert Markdown block until
/// the closing line is present, so the view does not briefly render controls
/// while the model is still writing JSON.
final class MarkdownStreamParser {
    private static let byteLimit = 256 * 1024
    private var source = ""
    private var result: [MarkdownBlock] = []

    func blocks(for text: String) -> [MarkdownBlock] {
        guard text.utf8.count <= Self.byteLimit else {
            return [.paragraph(String(decoding: text.utf8.prefix(Self.byteLimit), as: UTF8.self))]
        }
        if text == source { return result }
        source = text
        result = MarkdownBlock.parse(text)
        return result
    }

    func reset() {
        source = ""
        result.removeAll(keepingCapacity: true)
    }
}
