import Foundation

/// An immutable snapshot of the *visible body*, not quotes, trimmed text, or a command alias.
/// Only an explicit picker selection binds a session. Typing, paste, files and bots are plain.
struct SessionMentionDraft: Sendable {
    enum Failure: Error { case stale, invalidRange, badSelection, needsReselection }

    struct Span: Codable, Sendable {
        let offset: Int  // UTF-16, excluding any padding inserted by the picker
        let title: String
        let sessionID: String
        let raw: String

        var range: NSRange { NSRange(location: offset, length: 1 + title.utf16.count) }

        // The pinned DSH resolver checks canonical base64url(JSON.stringify(id)). Use the
        // host string unchanged; reject a stale/mismatched row rather than retargeting it.
        fileprivate var validRow: Bool {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard !title.isEmpty, !sessionID.isEmpty, let bytes = try? encoder.encode(sessionID) else { return false }
            let id = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            var escaped = ""
            for scalar in title.unicodeScalars {
                if scalar == "\\" || scalar == "]" { escaped += "\\" }
                escaped.unicodeScalars.append(scalar)
            }
            return raw.utf8.elementsEqual("@[\(escaped)](dsh-session:\(id))".utf8)
        }

        fileprivate func matches(_ text: String) -> Bool {
            guard let indices = SessionMentionDraft.indices(range, in: text) else { return false }
            return text[indices].utf8.elementsEqual(("@" + title).utf8)
        }
    }

    /// Stored as a single optional, versioned field in the existing draft transaction.
    /// Keep the exact body only for referenced drafts; revision belongs to the live composer.
    struct SavedV1: Codable, Sendable {
        let owner: String
        let body: String
        let spans: [Span]
    }

    let text: String
    let revision: UInt64
    let spans: [Span] // immutable, sorted and disjoint

    init(text: String, revision: UInt64 = 0) {
        self.init(text: text, revision: revision, spans: [])
    }

    private init(text: String, revision: UInt64, spans: [Span]) {
        self.text = text
        self.revision = revision
        self.spans = spans
    }

    func saved(owner: String) -> SavedV1? {
        spans.isEmpty ? nil : SavedV1(owner: owner, body: text, spans: spans)
    }

    /// Never pass nil for a present but undecodable field. Legacy dictionaries cannot
    /// prove where a selection was made: preserve text and ask for explicit reselection.
    static func restore(_ saved: SavedV1?, owner: String, body: String, revision: UInt64,
                        legacyMentions: Bool) throws -> Self {
        guard !legacyMentions else { throw Failure.needsReselection }
        guard let saved else { return Self(text: body, revision: revision) }
        guard !owner.isEmpty, saved.owner.utf8.elementsEqual(owner.utf8),
              saved.body.utf8.elementsEqual(body.utf8), !saved.spans.isEmpty else { throw Failure.needsReselection }
        var end = 0
        for span in saved.spans {
            guard span.offset >= end, span.matches(body), span.validRow else { throw Failure.needsReselection }
            end = span.offset + span.range.length
        }
        let draft = Self(text: body, revision: revision, spans: saved.spans)
        guard draft.hasSeparatedSpans else { throw Failure.needsReselection }
        return draft
    }

    /// Include the composer's identity when checking an event's origin in the caller.
    func matches(body: String, revision: UInt64) -> Bool {
        self.revision == revision && text.utf8.elementsEqual(body.utf8)
    }

    /// An explicit edit in the old body. Replacing with identical text still removes
    /// touched selections. Never derive this range from a common prefix or suffix.
    func replacing(_ old: NSRange, with replacement: String, at expected: UInt64) throws -> Self {
        try replace(old, with: replacement, at: expected, binding: nil)
    }

    func selecting(_ old: NSRange, title: String, sessionID: String, raw: String,
                   leadingSpace: Bool = false, at expected: UInt64) throws -> Self {
        guard expected == revision else { throw Failure.stale }
        guard Self.contains(old, length: text.utf16.count) else { throw Failure.invalidRange }
        let span = Span(offset: old.location + (leadingSpace ? 1 : 0), title: title, sessionID: sessionID, raw: raw)
        guard span.validRow else { throw Failure.badSelection }
        return try replace(old, with: (leadingSpace ? " " : "") + "@" + title + " ", at: expected, binding: span)
    }

    /// A committed NSTextStorage character edit, *not* a shouldChange proposal.
    /// editedRange describes the new text. Validate the unchanged sides byte-for-byte
    /// against this exact revision, even for a same-length or same-value overwrite.
    func applying(editedRange: NSRange, changeInLength delta: Int, after: String, at expected: UInt64) throws -> Self {
        guard revision == expected else { throw Failure.stale }
        let n = after.utf16.count
        guard n - text.utf16.count == delta, Self.contains(editedRange, length: n) else { throw Failure.invalidRange }
        let old = NSRange(location: editedRange.location, length: editedRange.length - delta)
        guard let r = Self.indices(old, in: text) else { throw Failure.invalidRange }
        let prefix = text[..<r.lowerBound].utf8, suffix = text[r.upperBound...].utf8
        guard prefix.elementsEqual(after.utf8.prefix(prefix.count)),
              suffix.elementsEqual(after.utf8.suffix(suffix.count)) else { throw Failure.invalidRange }
        return try rebased(old, after: after, binding: nil)
    }

    /// A surviving span must not look like part of a different token after an edit.
    /// Chinese and ordinary sentence punctuation may still abut a real selection.
    var hasSeparatedSpans: Bool {
        let left = "([{（［【《「『：:、，,；;"
        let right = ")]}）］】》」』、，。！？；：,!?;"
        return spans.allSatisfy { span in
            guard let r = Self.indices(span.range, in: text) else { return false }
            let previous = r.lowerBound == text.startIndex ? nil : text[text.index(before: r.lowerBound)]
            let following = r.upperBound == text.endIndex ? nil : text[r.upperBound]
            return (previous.map { $0.isWhitespace || left.contains($0) } ?? true)
                && (following.map { $0.isWhitespace || right.contains($0) } ?? true)
        }
    }

    /// Expand the captured body once. No searching, alias replacement, or rescanning raw data.
    func expanded() throws -> String {
        guard !spans.isEmpty else { return text }
        guard hasSeparatedSpans else { throw Failure.needsReselection }
        var result = ""
        var start = text.startIndex
        for span in spans {
            guard let r = Self.indices(span.range, in: text), start <= r.lowerBound else { throw Failure.needsReselection }
            result += text[start..<r.lowerBound]
            result += span.raw
            start = r.upperBound
        }
        result += text[start...]
        return result
    }

    private func replace(_ old: NSRange, with replacement: String, at expected: UInt64, binding: Span?) throws -> Self {
        guard expected == revision else { throw Failure.stale }
        guard let r = Self.indices(old, in: text) else { throw Failure.invalidRange }
        var after = text
        after.replaceSubrange(r, with: replacement)
        guard binding?.matches(after) != false else { throw Failure.badSelection }
        return try rebased(old, after: after, binding: binding)
    }

    private func rebased(_ old: NSRange, after: String, binding: Span?) throws -> Self {
        guard revision != .max else { throw Failure.stale }
        let delta = after.utf16.count - text.utf16.count
        // An empty range with no replacement touched no characters. It is distinct
        // from overwriting a nonempty range with its existing value.
        if old.length == 0 && delta == 0 { return Self(text: after, revision: revision + 1, spans: spans) }
        var updated = [Span]()
        var pending = binding
        for span in spans {
            let next: Span
            if span.offset + span.range.length <= old.location {
                next = span
            } else if span.offset >= old.location + old.length {
                if let new = pending { updated.append(new); pending = nil }
                next = Span(offset: span.offset + delta, title: span.title, sessionID: span.sessionID, raw: span.raw)
            } else {
                continue  // touched, including an insertion strictly inside
            }
            // Even a nearby edit can join a combining mark to a former token.
            if next.matches(after) { updated.append(next) }
        }
        if let new = pending { updated.append(new) }
        return Self(text: after, revision: revision + 1, spans: updated)
    }

    private static func contains(_ r: NSRange, length: Int) -> Bool {
        r.location >= 0 && r.length >= 0 && r.location <= length && r.length <= length - r.location
    }

    private static func indices(_ range: NSRange, in text: String) -> Range<String.Index>? {
        let units = text.utf16
        guard contains(range, length: units.count) else { return nil }
        // A UTF-16 or scalar position need not be a Swift Character boundary.
        let lower = units.index(units.startIndex, offsetBy: range.location)
        let upper = units.index(lower, offsetBy: range.length)
        guard let start = String.Index(lower, within: text),
              let end = String.Index(upper, within: text) else { return nil }
        return start..<end
    }
}
