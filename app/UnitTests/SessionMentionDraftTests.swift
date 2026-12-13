import Foundation

@main
enum SessionMentionDraftTests {
    typealias Draft = SessionMentionDraft
    static let a = "@[题](dsh-session:IkEi)"
    static let b = "@[题](dsh-session:IkIi)"

    static func main() throws {
        var checks = 0
        func expect(_ value: Bool, line: Int = #line) {
            precondition(value, "failed at line \(line)")
            checks += 1
        }
        func rejects(_ failure: Draft.Failure, _ work: () throws -> Draft, line: Int = #line) {
            do { _ = try work(); preconditionFailure("unexpected success at line \(line)") }
            catch { expect(error as? Draft.Failure == failure, line: line) }
        }
        func range(_ offset: Int, _ length: Int = 0) -> NSRange { NSRange(location: offset, length: length) }
        func end(_ d: Draft) -> NSRange { range(d.text.utf16.count) }

        // Equal titles bind distinct IDs; literal aliases, mail, file and Bot insertions stay literal.
        let one = try Draft(text: "@t").selecting(range(0, 2), title: "题", sessionID: "A", raw: a, at: 0)
        expect(try one.expanded() == a + " ")
        let mergedTitle = try one.replacing(range(2, 1), with: "目", at: 1)
        let mergedEmail = try one.replacing(range(0), with: "me", at: 1)
        let mergedPath = try one.replacing(range(2, 1), with: "/file.md", at: 1)
        for draft in [mergedTitle, mergedEmail, mergedPath] {
            expect(!draft.hasSeparatedSpans && draft.spans.count == 1)
            do { _ = try draft.expanded(); preconditionFailure("glued reference sent") }
            catch { expect(error as? Draft.Failure == .needsReselection) }
            rejects(.needsReselection) {
                try Draft.restore(draft.saved(owner: "s"), owner: "s", body: draft.text, revision: 4, legacyMentions: false)
            }
        }
        let punctuated = try one.replacing(range(2, 1), with: "，请复习", at: 1)
        expect(punctuated.hasSeparatedSpans)
        expect(try punctuated.expanded() == a + "，请复习")
        let pair = try one.selecting(end(one), title: "题", sessionID: "B", raw: b, at: 1)
        expect(pair.text == "@题 @题 " && pair.spans.map(\.offset) == [0, 3])
        expect(try pair.expanded() == "\(a) \(b) ")
        let literal = "@题 @题目 me@题.com @\"题 文件.md\" @题/ @Bot @群"
        let pasted = try pair.replacing(end(pair), with: literal, at: 2)
        expect(try pasted.expanded() == "\(a) \(b) " + literal)
        expect(try Draft(text: literal).expanded() == literal)
        let raw = #"@[A\]\\@题](dsh-session:IkMi)"#
        let nested = try pair.selecting(range(3), title: #"A]\@题"#, sessionID: "C", raw: raw, at: 2)
        expect(try nested.expanded() == "\(a) \(raw) \(b) ")
        let tray = try Draft(text: "请读").selecting(range(2), title: "题", sessionID: "B",
                                                  raw: b, leadingSpace: true, at: 0)
        expect(try tray.expanded() == "请读 \(b) ")
        expect(tray.spans[0].offset == 3)
        rejects(.badSelection) { try one.selecting(end(one), title: "题", sessionID: "B", raw: a, at: 1) }
        rejects(.badSelection) { try one.selecting(end(one), title: "另", sessionID: "A", raw: a, at: 1) }
        rejects(.badSelection) { try one.selecting(end(one), title: "题", sessionID: "A", raw: a + b, at: 1) }

        // Real fixed DSH 0.2.2-rc.5 format vectors, including unescaped slashes and base64url.
        for (id, payload) in [("a/中文", "ImEv5Lit5paHIg"), ("🪸/🏳️‍🌈", "IvCfqrgv8J-Ps--4j-KAjfCfjIgi"),
                              ("x\na\t", "InhcbmFcdCI"), ("café", "ImNhZsOpIg"), ("cafe\u{301}", "ImNhZmXMgSI")] {
            let wire = "@[题](dsh-session:\(payload))"
            let picked = try Draft(text: "").selecting(range(0), title: "题", sessionID: id, raw: wire, at: 0)
            expect(try picked.expanded().utf8.elementsEqual((wire + " ").utf8))
        }
        rejects(.badSelection) {
            try one.selecting(end(one), title: "题", sessionID: "café", raw: "@[题](dsh-session:ImNhZmXMgSI)", at: 1)
        }

        // Same-value edits, partial edits, deleting/retyping, and cut/paste cannot invent bindings.
        let untouched = try pair.replacing(range(1), with: "", at: 2)
        expect(try untouched.expanded() == "\(a) \(b) ")
        let file = try pair.replacing(range(0, 2), with: "@题", at: 2)
        expect(try file.expanded() == "@题 \(b) ")
        let same = try pair.applying(editedRange: range(0, 2), changeInLength: 0, after: pair.text, at: 2)
        expect(same.revision == 3 && same.spans.map(\.sessionID) == ["B"])
        expect(try same.expanded() == "@题 \(b) ")
        rejects(.stale) { try same.replacing(end(same), with: "x", at: 2) }
        let deleted = try pair.replacing(range(0, 3), with: "", at: 2)
        expect(try deleted.expanded() == b + " ")
        let retyped = try deleted.replacing(range(0), with: "@题 ", at: 3)
        expect(try retyped.expanded() == "@题 \(b) ")
        expect(!retyped.matches(body: pair.text, revision: 2))
        let cut = try pair.replacing(range(0, 5), with: "@题 @题", at: 2)
        expect(cut.spans.isEmpty)
        let inside = try pair.replacing(range(4), with: "长", at: 2)
        expect(try inside.expanded() == "\(a) @长题 ")
        let changed = try pair.selecting(range(0, 3), title: "题", sessionID: "B", raw: b, at: 2)
        expect(try changed.expanded() == "\(b) \(b) ")
        expect(try pair.expanded() == "\(a) \(b) ") // captured send/failed draft remains immutable

        // Explicit UTF-16 offsets, not Character count. No edits splitting a grapheme.
        let prefix = "👩🏽‍💻e\u{301}\r\n"
        let n = prefix.utf16.count
        let before = try pair.applying(editedRange: range(0, n), changeInLength: n, after: prefix + pair.text, at: 2)
        expect(before.spans.map(\.offset) == [n, n + 3])
        expect(try before.expanded() == prefix + "\(a) \(b) ")
        for i in [1, 2, n - 3, n - 1] {
            rejects(.invalidRange) { try before.replacing(range(i), with: "!", at: 3) }
        }
        let trimmed = try before.applying(editedRange: range(0), changeInLength: -n, after: pair.text, at: 3)
        expect(try trimmed.expanded() == "\(a) \(b) ")
        let composed = "é", decomposed = "e\u{301}"
        expect(composed == decomposed && !composed.utf8.elementsEqual(decomposed.utf8))
        let exact = try Draft(text: "").selecting(range(0), title: composed, sessionID: "A",
                                                  raw: "@[\(composed)](dsh-session:IkEi)", at: 0)
        let alternate = "@\(decomposed) "
        expect(!exact.matches(body: alternate, revision: 1))
        let normalized = try exact.applying(editedRange: range(1, 2), changeInLength: 1, after: alternate, at: 1)
        expect(normalized.spans.isEmpty && normalized.text.utf8.elementsEqual(alternate.utf8))
        rejects(.invalidRange) {
            try exact.applying(editedRange: range(3, 1), changeInLength: 1, after: alternate, at: 1)
        }
        let joined = try one.applying(editedRange: range(2, 1), changeInLength: 1, after: "@题\u{301} ", at: 1)
        expect(joined.spans.isEmpty)
        rejects(.invalidRange) { try pair.applying(editedRange: range(0, 2), changeInLength: 0, after: "@题 @甲 ", at: 2) }
        rejects(.invalidRange) { try pair.applying(editedRange: range(4, 1), changeInLength: 0, after: "@乙 @题 ", at: 2) }
        rejects(.invalidRange) { try pair.applying(editedRange: range(0), changeInLength: .min, after: pair.text, at: 2) }
        for r in [range(-1), range(NSNotFound), range(1, .max), range(2, -1), range(7)] {
            rejects(.invalidRange) { try pair.replacing(r, with: "x", at: 2) }
        }
        rejects(.stale) { try Draft(text: "", revision: .max).replacing(range(0), with: "x", at: .max) }

        // Persist only selected spans, bound to owner and the exact body (without quotes).
        let data = try JSONEncoder().encode(pair.saved(owner: "private-A"))
        let saved = try JSONDecoder().decode(Draft.SavedV1.self, from: data)
        func restore(_ source: Draft.SavedV1?, owner: String = "private-A", legacy: Bool = false) throws -> Draft {
            try Draft.restore(source, owner: owner, body: pair.text, revision: 90, legacyMentions: legacy)
        }
        let restored = try restore(saved)
        expect(restored.revision == 90)
        expect(try restored.expanded() == "\(a) \(b) ")
        expect(try restore(nil).spans.isEmpty)
        rejects(.needsReselection) { try restore(nil, legacy: true) }
        rejects(.needsReselection) { try restore(saved, legacy: true) }
        rejects(.needsReselection) { try restore(saved, owner: "private-B") }
        rejects(.needsReselection) {
            try Draft.restore(exact.saved(owner: "A"), owner: "A", body: alternate, revision: 10, legacyMentions: false)
        }
        let invalid: [[Draft.Span]] = [
            [], [saved.spans[1], saved.spans[0]], [saved.spans[0], saved.spans[0]],
            [.init(offset: .max, title: "题", sessionID: "A", raw: a)],
            [.init(offset: 1, title: "题", sessionID: "A", raw: a)],
            [.init(offset: 0, title: "题", sessionID: "B", raw: a)]
        ]
        for spans in invalid {
            rejects(.needsReselection) { try restore(.init(owner: saved.owner, body: saved.body, spans: spans)) }
        }
        let command = try pair.replacing(range(0), with: "  /目标 ", at: 2)
        expect(try command.expanded() == "  /目标 \(a) \(b) ")
        print("SessionMentionDraft: \(checks) checks passed")
    }
}
