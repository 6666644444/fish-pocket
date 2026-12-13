import XCTest
@testable import DshIOS

final class ConversationShareTests: XCTestCase {
    private func opening() -> TimelineBuilder {
        var b = TimelineBuilder()
        let events: [JSON] = [
            ["seq": 1, "type": "turn/start", "data": ["turn": 17]],
            ["seq": 2, "type": "user/message", "data": ["content": [
                ["type": "text", "text": "Q1"], ["type": "file", "name": "old.pdf"]
            ]]],
            ["seq": 3, "time": 3000, "type": "assistant/message", "data": ["turn": 17, "message": ["content": [
                ["type": "text", "text": "A1"], ["type": "tool-call", "id": "call1", "name": "read"]
            ]]]],
            ["seq": 4, "type": "tool/result", "data": ["callId": "call1", "message": ["content": [
                ["type": "text", "text": "result"]
            ]]]],
            ["seq": 5, "type": "agent/inbox/spliced", "data": [
                "target": "next-step", "inserted": [["id": "next", "source": ["kind": "user"]]]
            ]],
            ["seq": 6, "type": "agent/inbox/spliced", "data": ["target": "next-step", "removedCount": 1]],
            ["seq": 7, "type": "user/message", "data": ["id": "next", "content": [
                ["type": "text", "text": "Q2"], ["type": "image"], ["type": "file", "name": "new.pdf"]
            ]]]
        ]
        for event in events { _ = b.apply(event) }
        return b
    }

    private func close(_ b: inout TimelineBuilder, content: JSON, reason: JSON = "completed") {
        _ = b.apply(["seq": 8, "time": 8000, "type": "assistant/message",
                     "data": ["turn": 17, "message": ["content": content]]])
        _ = b.apply(["seq": 9, "time": 9000, "type": "turn/end", "data": ["turn": 17, "reason": ["kind": reason]]])
    }

    func testReplyPicksOnlyTheSteeringQuestionAndItsAttachments() {
        var b = opening()
        XCTAssertEqual(b.turnInfo[17]?.steered, true)
        close(&b, content: [["type": "reasoning", "text": "hidden"], ["type": "text", "text": "A2"],
                            ["type": "text", "text": "end"]])
        let rounds = ShareRound.rounds(items: b.items, running: b.running)
        let ids = ShareRound.initialSelection(in: rounds, turn: 17)
        XCTAssertEqual(ids, ["u7"])
        XCTAssertEqual(rounds.filter { ids.contains($0.id) }.flatMap(\.entries), [
            .user(text: "Q2", images: 1, files: ["new.pdf"]), .reply(text: "A2\n\nend", work: nil)
        ])
        XCTAssertEqual(ShareRound.initialSelection(in: rounds, turn: nil), ["u2", "u7"])
        XCTAssertEqual(ShareRound.initialSelection(in: rounds, turn: 404), [])
    }

    func testMissingTerminalContentDoesNotSelectEarlierWork() {
        var b = opening()
        close(&b, content: [["type": "image"]])
        let rounds = ShareRound.rounds(items: b.items, running: b.running)
        XCTAssertEqual(ShareRound.initialSelection(in: rounds, turn: 17), [])
    }

    func testOpenTurnDoesNotDefaultToAllEvenAfterDisconnect() {
        let b = opening()
        for running in [false, true] {
            let rounds = ShareRound.rounds(items: b.items, running: running)
            XCTAssertEqual(ShareRound.initialSelection(in: rounds, turn: 17), [])
        }
    }

    func testStoppedReplyKeepsItsOwnTextAndWorkSummary() {
        var b = opening()
        close(&b, content: [["type": "text", "text": "partial"], ["type": "tool-call", "id": "last", "name": "read"]],
              reason: "aborted")
        let rounds = ShareRound.rounds(items: b.items, running: b.running)
        XCTAssertEqual(ShareRound.initialSelection(in: rounds, turn: 17), ["u7"])
        guard case .reply("partial", .some)? = rounds.last?.entries.last else { return XCTFail("Lost partial reply") }
    }

    func testModeratedInputDoesNotPairAnswerWithPreviousPrompt() {
        let items: [TimelineItem] = [
            .user(seq: 1, text: "Q1", attachments: [], requestId: nil),
            .moderated(seq: 2),
            .assistant(turn: 3, blocks: [.text(id: "a", text: "A3")], startedAt: nil, endedAt: Date())
        ]
        let rounds = ShareRound.rounds(items: items, running: false)
        let ids = ShareRound.initialSelection(in: rounds, turn: 3)
        XCTAssertEqual(rounds.filter { ids.contains($0.id) }.flatMap(\.entries), [.reply(text: "A3", work: nil)])
    }

    func testQueuedInputAndLateEventsDoNotChangeSelection() {
        var b = opening()
        close(&b, content: [["type": "text", "text": "A2"]])
        let snapshot = ShareRound.rounds(items: b.items, running: b.running)
        _ = b.apply(["seq": 10, "type": "agent/inbox/spliced",
                     "data": ["target": "next-turn", "inserted": [["id": "queued", "source": ["kind": "user"]]]]])
        XCTAssertEqual(ShareRound.rounds(items: b.items, running: b.running), snapshot)
        _ = b.apply(["seq": 11, "type": "user/message", "data": ["content": [["type": "text", "text": "Q3"]]]])
        XCTAssertEqual(snapshot.map(\.id), ["u2", "u7"])
        let later = ShareRound.rounds(items: b.items, running: b.running)
        XCTAssertEqual(ShareRound.initialSelection(in: later, turn: 17), ["u7"])
        XCTAssertEqual(ShareRound.initialSelection(in: later, turn: nil), ["u2", "u7", "u11"])
    }

    func testChangedReplyWithSameTurnNumberAndDatesCannotResolve() {
        var b = opening()
        close(&b, content: [["type": "text", "text": "A2"]])
        let stale = TimelineItem.assistant(turn: 17, blocks: [.text(id: "8-0", text: "replaced")],
                                           startedAt: Date(timeIntervalSince1970: 8), endedAt: Date(timeIntervalSince1970: 9))
        let sources: [TimelineItem?] = [nil, b.items.first, stale]
        for source in sources {
            let focus = ShareFocus(title: "Q1", items: b.items, running: false, origin: .reply(source))
            XCTAssertTrue(focus.initial.isEmpty)
            XCTAssertTrue(focus.visible(showAll: false).isEmpty)
            XCTAssertEqual(focus.visible(showAll: true).map(\.id), ["u2", "u7"])
            XCTAssertNotEqual(focus.title(for: focus.initial), "Q1")
        }
    }

    func testReplyPreviewAndFilenameExcludeUnselectedQuestion() {
        var b = opening()
        close(&b, content: [["type": "text", "text": "A2"]])
        let reply = ShareFocus(title: "Q1", items: b.items, running: false, origin: .reply(b.items.last))
        XCTAssertEqual(reply.initial, ["u7"])
        XCTAssertEqual(reply.visible(showAll: false).map(\.id), ["u7"])
        XCTAssertNotEqual(reply.title(for: reply.initial), "Q1")
        let header = ShareFocus(title: "Q1", items: b.items, running: false, origin: .conversation)
        XCTAssertEqual(header.initial, ["u2", "u7"])
        XCTAssertEqual(header.title(for: header.initial), "Q1")
        XCTAssertNotEqual(header.title(for: ["u7"]), "Q1")
    }

    func testSwitchingBackDoesNotReusePendingRender() {
        var selection = ShareSelection(ids: ["u2"])
        let old = selection.revision
        selection.replace(with: ["u7"])
        let intermediate = selection.revision
        selection.replace(with: ["u2"])
        XCTAssertNotEqual(old, intermediate)
        XCTAssertNotEqual(selection.revision, old)
        XCTAssertNotEqual(selection.revision, intermediate)
        XCTAssertEqual(selection.ids, ["u2"])
    }

    func testTwoClosedRepliesWithSameTurnAreAmbiguous() {
        let items: [TimelineItem] = [
            .user(seq: 1, text: "Q1", attachments: [], requestId: nil),
            .assistant(turn: 3, blocks: [.text(id: "1", text: "A1")], startedAt: nil, endedAt: Date()),
            .user(seq: 2, text: "Q2", attachments: [], requestId: nil),
            .assistant(turn: 3, blocks: [.text(id: "2", text: "A2")], startedAt: nil, endedAt: Date())
        ]
        let focus = ShareFocus(title: "Q1", items: items, running: false, origin: .reply(items.last))
        XCTAssertTrue(focus.initial.isEmpty)
    }

    func testQuestionReplyAndOrphanedTurnAreSeparateFromPreviousPrompt() {
        let items: [TimelineItem] = [
            .user(seq: 1, text: "Q1", attachments: [], requestId: nil),
            .assistant(turn: 3, blocks: [.text(id: "1", text: "A1")], startedAt: nil, endedAt: Date()),
            .questionReply(QuestionReply(seq: 5, time: Date(), text: "follow-up")),
            .assistant(turn: 4, blocks: [.text(id: "2", text: "A2")], startedAt: nil, endedAt: Date()),
            .assistant(turn: 5, blocks: [.text(id: "3", text: "A3")], startedAt: nil, endedAt: Date())
        ]
        let card = ShareFocus(title: "Q1", items: items, running: false, origin: .reply(items[3]))
        XCTAssertEqual(card.visible(showAll: false).flatMap(\.entries), [
            .user(text: "follow-up", images: 0, files: []), .reply(text: "A2", work: nil)
        ])
        let orphan = ShareFocus(title: "Q1", items: items, running: false, origin: .reply(items.last))
        XCTAssertEqual(orphan.visible(showAll: false).flatMap(\.entries), [.reply(text: "A3", work: nil)])
    }
}
