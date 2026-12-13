import Foundation

/// Conversation-draft storage boundary. The body passed here excludes the serialized quote rail.
enum DraftReferenceRecord {
    private static let field = "sessionMentionSpansV1"
    private static let reviewField = "sessionMentionReviewRequired"

    enum Recovered {
        case ready(SessionMentionDraft)
        case review(SessionMentionDraft)

        var draft: SessionMentionDraft {
            switch self {
            case .ready(let draft), .review(let draft): return draft
            }
        }

        var needsReview: Bool {
            if case .review = self { return true }
            return false
        }
    }

    static func restore(fields: [String: JSON], owner: String, body: String, revision: UInt64) -> Recovered {
        let plain = SessionMentionDraft(text: body, revision: revision)
        let malformedOrLegacy = fields["mentions"].map { $0 != .object([:]) } ?? false
        let unknownVersion = fields.keys.contains { $0.hasPrefix("sessionMentionSpans") && $0 != field }
        // An undecodable or unknown marker is not evidence that this draft was approved.
        guard !malformedOrLegacy, !unknownVersion, fields[reviewField] == nil else { return .review(plain) }
        guard let payload = fields[field] else { return .ready(plain) }
        guard let saved = try? payload.decode(SessionMentionDraft.SavedV1.self),
              let bound = try? SessionMentionDraft.restore(saved, owner: owner, body: body,
                                                           revision: revision, legacyMentions: false) else {
            return .review(plain)
        }
        return .ready(bound)
    }

    static func encode(_ draft: SessionMentionDraft, owner: String, needsReview: Bool) -> [String: JSON] {
        // Preserve the warning across autosave even after the unsafe legacy map is no longer written.
        if needsReview { return [reviewField: .bool(true)] }
        guard let record = draft.saved(owner: owner) else { return [:] }
        guard !owner.isEmpty, let data = try? JSONEncoder().encode(record),
              let payload = try? JSONDecoder().decode(JSON.self, from: data) else {
            return [reviewField: .bool(true)]
        }
        return [field: payload]
    }
}
