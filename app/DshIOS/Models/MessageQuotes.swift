import Foundation

/// Quoting text from the conversation, as the official web does (`dsh-message-quotes`): a quote is
/// sent as an ordinary Markdown blockquote and nothing else. A message carries no quote field;
/// a sent message shows its quotes by recognizing explicitly marked blockquote lines, so a
/// hand-written `> …` shows the same way.
enum MessageQuotes {
    /// One `> `-prefixed line per line of the selected text (`formatQuoteText`).
    static func format(_ text: String) -> String {
        normalized(text).split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
    }

    /// The selected text back from consecutive blockquote lines: one marker off each (`quoteTextOf`).
    static func decode(_ text: String) -> String {
        normalized(text).replacing(#/(?m)^ {0,3}>[ \t]?/#, with: "")
    }

    /// Consecutive lines marked `>` (up to three leading spaces), whose text is not blank
    /// (`messageQuoteRanges`). No lazy continuation and no code fences, as upstream.
    static func ranges(in text: String) -> [Range<String.Index>] {
        text.matches(of: #/(?m)^ {0,3}>[^\r\n]*(?:\r?\n {0,3}>[^\r\n]*)*/#)
            .map(\.range)
            .filter { !decode(String(text[$0])).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The draft as the model reads it. The quotes come first, in the order they were added, each a
    /// blockquote; quotes and text are set apart by a blank line (`serializeDraftPrompt`).
    static func compose(quotes: [String], text: String) -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (quotes.map(format) + (body.isEmpty ? [] : [body])).joined(separator: "\n\n")
    }

    enum Segment: Hashable {
        case text(String)
        case quote(String)
    }

    /// A sent message in display order. The blank line that sets a quote apart from what follows
    /// is not shown (the web shows it as a space in its inline layout).
    static func segments(_ text: String) -> [Segment] {
        let found = ranges(in: text)
        guard !found.isEmpty else { return [.text(text)] }
        var segments: [Segment] = []
        var cursor = text.startIndex
        func addText(_ upTo: String.Index) {
            let piece = String(text[cursor..<upTo]).trimmingCharacters(in: .newlines)
            if !piece.isEmpty { segments.append(.text(piece)) }
        }
        for range in found {
            addText(range.lowerBound)
            segments.append(.quote(decode(String(text[range]))))
            cursor = range.upperBound
        }
        addText(text.endIndex)
        return segments
    }

    /// One line for a list row (the queue): quotes as 「…」, whitespace folded.
    static func preview(_ text: String) -> String {
        segments(text).map { segment in
            switch segment {
            case .text(let text): text
            case .quote(let quote): "「\(quote)」"
            }
        }
        .joined(separator: " ")
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }
}

/// The composer's quotes in the web's draft store (`dsh.conversation.<sid>`): the stored text holds
/// each quote as its blockquote, `{offset, length, text}` saying where (UTF-16, as the web counts).
/// The quotes lead the stored text, each followed by a space, as quote nodes in the web's editor are.
enum DraftQuotes {
    static func store(quotes: [String], text: String) -> (text: String, quotes: [JSON]) {
        var stored = ""
        var spans: [JSON] = []
        for quote in quotes {
            let formatted = MessageQuotes.format(quote)
            spans.append(["offset": .number(Double(stored.utf16.count)), "length": .number(Double(formatted.utf16.count)), "text": .string(quote)])
            stored += formatted + " "
        }
        return (stored + text, spans)
    }

    /// The quotes back out of a stored draft, and the text without them. Spans that do not hold
    /// their blockquote are dropped and their text stays as it is.
    static func restore(text: String, quotes spans: [JSON]) -> (quotes: [String], text: String) {
        let stored = Array(text.utf16)
        var candidates: [(range: Range<Int>, text: String)] = []
        for span in spans {
            guard let offset = span["offset"].double.flatMap({ Int(exactly: $0) }),
                  let length = span["length"].double.flatMap({ Int(exactly: $0) }),
                  let quote = span["text"].string,
                  !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  offset >= 0, offset <= stored.count, length > 0, length <= stored.count - offset else { continue }
            let range = offset..<(offset + length)
            guard stored[range].elementsEqual(MessageQuotes.format(quote).utf16) else { continue }
            candidates.append((range, quote))
        }
        candidates.sort { $0.range.lowerBound < $1.range.lowerBound }
        if candidates.isEmpty { return ([], text) }

        // Overlapping claims (including duplicate spans) are ambiguous. Leave
        // that original text in the draft, even if each claim matches on its own.
        var earlierEnd = 0
        var cursor = 0
        var output: [UInt16] = []
        var quotes: [String] = []
        for (index, candidate) in candidates.enumerated() {
            let start = candidate.range.lowerBound
            let end = candidate.range.upperBound
            let overlapsEarlier = earlierEnd > start
            earlierEnd = max(earlierEnd, end)
            let next = index + 1
            let overlapsLater = next < candidates.count && candidates[next].range.lowerBound < end
            guard !overlapsEarlier, !overlapsLater else { continue }
            output.append(contentsOf: stored[cursor..<start])
            quotes.append(candidate.text)
            let nextStart = next < candidates.count ? candidates[next].range.lowerBound : stored.count
            cursor = end < nextStart && stored[end] == UInt16(UInt8(ascii: " ")) ? end + 1 : end
        }
        output.append(contentsOf: stored[cursor..<stored.count])
        return (quotes, String(decoding: output, as: UTF16.self))
    }
}
