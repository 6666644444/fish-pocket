import Foundation

@main enum DraftReferenceRecordTests {
    static func main() throws {
        var passed = 0
        func expect(_ value: Bool, _ message: String) {
            guard value else { fatalError(message) }
            passed += 1
        }
        let start = "👩🏽‍🔬 复习 @"
        let title = "同名笔记"
        let raw = "@[同名笔记](dsh-session:IkEi)"
        let plain = SessionMentionDraft(text: start, revision: 8)
        let live = try plain.selecting(NSRange(location: start.utf16.count - 1, length: 1),
                                       title: title, sessionID: "A", raw: raw, at: 8)
        let saved = DraftReferenceRecord.encode(live, owner: "study-1", needsReview: false)
        func restore(_ fields: [String: JSON], _ owner: String = "study-1", body: String? = nil)
        -> DraftReferenceRecord.Recovered {
            DraftReferenceRecord.restore(fields: fields, owner: owner, body: body ?? live.text, revision: 42)
        }

        let quote = "@同名笔记 (someone else's text)"
        let packed = DraftQuotes.store(quotes: [quote], text: live.text)
        let combined = saved.merging(["quotes": .array(packed.quotes), "text": .string(packed.text)]) { first, _ in first }
        let storage = try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(JSON.object(combined)))
        let restored = DraftQuotes.restore(text: storage["text"].string!, quotes: storage["quotes"].array)
        let recovered = restore(storage.object, body: restored.text)
        expect(restored.quotes == [quote] && !recovered.needsReview && recovered.draft.revision == 42, "separate quote and body")
        let expanded = try recovered.draft.expanded()
        expect(expanded == "👩🏽‍🔬 复习 " + raw + " ", "bound body only")
        expect(MessageQuotes.compose(quotes: restored.quotes, text: expanded).hasPrefix("> " + quote), "quote remains literal")
        expect(restore(saved, body: packed.text).needsReview, "must not restore against packed quotes")
        expect(restore(saved, "study-2").needsReview, "do not cross owner")
        expect(restore(saved, body: live.text + "changed").needsReview, "mismatch not retargeted")
        expect(!restore(["mentions": .object([:])]).needsReview, "legacy plain control")
        expect(restore(["mentions": .object(["@同名笔记": .string(raw)])]).needsReview, "legacy titles carry no positions")
        expect(restore(["mentions": .null]).needsReview, "malformed legacy field")
        expect(restore(["sessionMentionSpansV1": .null]).needsReview, "present invalid is not missing")
        expect(restore(["sessionMentionSpansV2": .object([:])]).needsReview, "unknown version")
        expect(restore(saved.merging(["sessionMentionSpansV2": .object([:])]) { first, _ in first }).needsReview,
               "mixed versions do not use the older one")
        let blocked = DraftReferenceRecord.encode(live, owner: "study-1", needsReview: true)
        expect(blocked["sessionMentionSpansV1"] == nil && restore(blocked).needsReview, "review marker survives autosave")
        expect(restore(["sessionMentionReviewRequired": .bool(false)]).needsReview, "malformed marker stays blocked")
        expect(restore(DraftReferenceRecord.encode(live, owner: "", needsReview: false)).needsReview, "ownerless save")
        expect(!restore(DraftReferenceRecord.encode(SessionMentionDraft(text: live.text), owner: "study-1", needsReview: false))
               .needsReview, "explicit plain body")
        print("Draft reference record: \(passed) passed")
    }
}
