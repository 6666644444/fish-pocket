import Foundation

/// One editor's projection of one immutable composer generation. The native
/// coordinator replaces this value on render/commit. A proposal (shouldChange)
/// is not proof of an edit: use only committed character-storage notifications.
struct DraftEditorCapture {
    private struct CharacterEdit {
        let range: NSRange  // in the updated UTF-16 string
        let delta: Int
        let body: String
    }

    struct Commit {
        let draft: SessionMentionDraft
        let needsReview: Bool
    }

    let owner: ObjectIdentifier
    let draft: SessionMentionDraft
    private(set) var pending = false
    private var edit: CharacterEdit?

    init(owner: ObjectIdentifier, draft: SessionMentionDraft) {
        self.owner = owner
        self.draft = draft
    }

    func matches(owner: ObjectIdentifier, current: SessionMentionDraft) -> Bool {
        self.owner == owner && draft.matches(body: current.text, revision: current.revision)
    }

    /// A stale or uncommitted view cannot submit a newer draft. The trigger
    /// detector works at end of input only, never at an arbitrary selection.
    func allowsAction(owner: ObjectIdentifier, current: SessionMentionDraft, body: String,
                      marked: Bool, selection: NSRange, requireTail: Bool) -> Bool {
        !pending && !marked && matches(owner: owner, current: current) && body.utf8.elementsEqual(draft.text.utf8)
            && (!requireTail || (selection.length == 0 && selection.location == body.utf16.count))
    }

    mutating func record(editedRange: NSRange, changeInLength: Int, after: String) {
        // Multiple changes before one delegate commit cannot be represented by
        // the last range alone. A zero-width no-op does not prove what changed.
        if pending || (editedRange.length == 0 && changeInLength == 0) {
            edit = nil
        } else {
            edit = CharacterEdit(range: editedRange, delta: changeInLength, body: after)
        }
        pending = true
    }

    func commit(owner: ObjectIdentifier, current: SessionMentionDraft, after: String) -> Commit? {
        guard matches(owner: owner, current: current), draft.revision != .max,
              pending || !after.utf8.elementsEqual(draft.text.utf8) else { return nil }
        // Don't put ordinary typing through an extra range conversion/full-body scan.
        if !draft.spans.isEmpty, let edit, edit.body.utf8.elementsEqual(after.utf8),
           let next = try? draft.applying(editedRange: edit.range, changeInLength: edit.delta,
                                         after: after, at: draft.revision) {
            return Commit(draft: next, needsReview: false)
        }
        // Never guess edit locations. Keep the visible result but don't permit
        // sending a previous association if even one binding is uncertain.
        return Commit(draft: SessionMentionDraft(text: after, revision: draft.revision + 1),
                      needsReview: !draft.spans.isEmpty)
    }
}
