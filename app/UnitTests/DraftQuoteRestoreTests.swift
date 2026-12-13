import Foundation

@main enum DraftQuoteRestoreTests {
    static func span(_ offset: Double, _ quote: String) -> JSON {
        ["offset": .number(offset), "length": .number(Double(MessageQuotes.format(quote).utf16.count)),
         "text": .string(quote)]
    }

    static func main() {
        let body = "这条也保留 👩‍🔬\n结尾"
        let quoted = ["一道题 👋", "First line\n第二行", "一道题 👋"]
        let complete = DraftQuotes.store(quotes: quoted, text: body)
        let fresh = DraftQuotes.restore(text: complete.text, quotes: Array(complete.quotes.reversed()))
        precondition(fresh.quotes == quoted && fresh.text == body, "valid out-of-order UTF-16 spans")

        let single = DraftQuotes.store(quotes: ["保留"], text: body)
        let repeated = DraftQuotes.restore(text: single.text, quotes: single.quotes + single.quotes)
        precondition(repeated.quotes.isEmpty && repeated.text == single.text, "ambiguous duplicates are literal text")

        let mixed = DraftQuotes.store(quotes: ["第1行\n第2行", "另一个引用"], text: body)
        let prefix = span(0, "第1行")
        let partial = DraftQuotes.restore(text: mixed.text, quotes: [prefix] + mixed.quotes)
        precondition(partial.quotes == ["另一个引用"] && partial.text == MessageQuotes.format("第1行\n第2行") + " " + body,
                     "a conflicting group cannot affect a disjoint valid quote")

        let fractional = DraftQuotes.restore(text: single.text, quotes: [span(0.5, "保留")])
        precondition(fractional.quotes.isEmpty && fractional.text == single.text, "fractional offsets are not exact offsets")

        let emoji = "👩‍🔬 "
        let prefixed = emoji + single.text
        let wrongUnits = DraftQuotes.restore(text: prefixed, quotes: [span(Double(emoji.count), "保留")])
        precondition(wrongUnits.quotes.isEmpty && wrongUnits.text == prefixed, "do not substitute character counts for UTF-16")
        let correctUnits = DraftQuotes.restore(text: prefixed, quotes: [span(Double(emoji.utf16.count), "保留")])
        precondition(correctUnits.quotes == ["保留"] && correctUnits.text == emoji + body, "registered UTF-16 span only")
        print("DraftQuoteRestore: 6 passed")
    }
}
