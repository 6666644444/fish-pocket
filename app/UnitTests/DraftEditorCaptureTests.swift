import Foundation

@main
enum DraftEditorCaptureTests {
    static func main() throws {
        final class Owner {}
        let first = Owner(), other = Owner()
        defer { withExtendedLifetime((first, other)) {} }
        let id = ObjectIdentifier(first), foreign = ObjectIdentifier(other)
        var checks = 0
        func expect(_ result: Bool, _ line: Int = #line) {
            precondition(result, "editor check failed at \(line)")
            checks += 1
        }
        func r(_ offset: Int, _ length: Int = 0) -> NSRange { NSRange(location: offset, length: length) }
        let a = "@[题](dsh-session:IkEi)", b = "@[题](dsh-session:IkIi)"
        let pair = try SessionMentionDraft(text: "")
            .selecting(r(0), title: "题", sessionID: "A", raw: a, at: 0)
            .selecting(r(3), title: "题", sessionID: "B", raw: b, at: 1)
        let base = DraftEditorCapture(owner: id, draft: pair)
        func allowed(_ state: DraftEditorCapture, marked: Bool = false, selection: NSRange = NSRange(location: 6, length: 0),
                     owner: ObjectIdentifier? = nil, current: SessionMentionDraft? = nil,
                     body: String? = nil, tail: Bool = true) -> Bool {
            state.allowsAction(owner: owner ?? id, current: current ?? pair, body: body ?? pair.text,
                               marked: marked, selection: selection, requireTail: tail)
        }
        expect(allowed(base))
        expect(!allowed(base, marked: true))
        expect(!allowed(base, marked: true, tail: false))
        expect(!allowed(base, selection: r(2)))
        expect(!allowed(base, selection: r(4, 2)))
        expect(!allowed(base, selection: r(NSNotFound)))
        expect(allowed(base, selection: r(2), tail: false))
        expect(!allowed(base, owner: foreign))
        expect(!allowed(base, current: SessionMentionDraft(text: pair.text, revision: 4)))
        expect(!allowed(base, body: "@题 @甲 "))
        expect(base.commit(owner: id, current: pair, after: pair.text) == nil)
        var overwrite = base
        overwrite.record(editedRange: r(0, 2), changeInLength: 0, after: pair.text)
        expect(!allowed(overwrite))
        expect(!allowed(overwrite, tail: false))
        let same = overwrite.commit(owner: id, current: pair, after: pair.text)!
        expect(same.draft.revision == 3 && !same.needsReview)
        expect(try same.draft.expanded() == "@题 \(b) ")
        expect(overwrite.commit(owner: foreign, current: pair, after: pair.text) == nil)
        expect(overwrite.commit(owner: id, current: same.draft, after: pair.text) == nil)
        expect(overwrite.commit(owner: id, current: SessionMentionDraft(text: "changed", revision: 2), after: pair.text) == nil)
        let prefix = "👩🏽‍💻e\u{301}\r\n"
        var insertion = base
        insertion.record(editedRange: r(0, prefix.utf16.count), changeInLength: prefix.utf16.count, after: prefix + pair.text)
        let inserted = insertion.commit(owner: id, current: pair, after: prefix + pair.text)!
        expect(try inserted.draft.expanded() == prefix + "\(a) \(b) ")
        expect(!inserted.needsReview)
        var deletion = base
        deletion.record(editedRange: r(0), changeInLength: -3, after: "@题 ")
        let deleted = deletion.commit(owner: id, current: pair, after: "@题 ")!
        expect(try deleted.draft.expanded() == b + " ")
        expect(!deleted.needsReview)
        var invalid = base
        invalid.record(editedRange: r(NSNotFound), changeInLength: -1, after: "@题 @题")
        var multiple = overwrite
        multiple.record(editedRange: r(3, 2), changeInLength: 0, after: pair.text)
        var empty = base
        empty.record(editedRange: r(1), changeInLength: 0, after: pair.text)
        for (event, after) in [(base, "new"), (overwrite, "mismatch"), (invalid, "@题 @题"),
                               (multiple, pair.text), (empty, pair.text)] {
            let decision = event.commit(owner: id, current: pair, after: after)!
            expect(decision.needsReview && decision.draft.spans.isEmpty)
            expect(decision.draft.text.utf8.elementsEqual(after.utf8) && decision.draft.revision == 3)
        }
        let plain = SessionMentionDraft(text: "é")
        let editor = DraftEditorCapture(owner: id, draft: plain)
        let normal = editor.commit(owner: id, current: plain, after: "e\u{301}")!
        expect(normal.draft.text.utf8.elementsEqual("e\u{301}".utf8) && !normal.needsReview)
        expect(!editor.matches(owner: id, current: SessionMentionDraft(text: "e\u{301}")))
        let max = SessionMentionDraft(text: "", revision: .max)
        expect(DraftEditorCapture(owner: id, draft: max).commit(owner: id, current: max, after: "x") == nil)
        print("DraftEditorCapture: \(checks) checks passed")
    }
}
