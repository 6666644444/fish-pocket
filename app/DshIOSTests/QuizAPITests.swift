import XCTest
@testable import DshIOS

/// The question bank's wire format (Learning/QuizViews.swift), against replies shaped like
/// engine/plugins/learning/store.mjs sends. No engine runs here.
final class QuizAPITests: XCTestCase {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    func testDecodesQuestionsWithAndWithoutTheAnswer() throws {
        let list = #"{"ok":true,"result":[{"id":3,"kind":"choice","prompt":"2+2=?","options":["3","4"],"topic":"算术","source":"model","sessionId":"s","createdAt":1,"attempts":2,"lastVerdict":"incorrect","inMistakes":true,"mistakeStreak":0}]}"#
        let questions = try LearningAPI.decode([QuizQuestion].self, data: data(list), status: 200)
        XCTAssertEqual(questions.first?.options, ["3", "4"])
        XCTAssertNil(questions.first?.answer)
        XCTAssertEqual(questions.first?.mistakeStreak, 0)
        let one = #"{"ok":true,"result":{"id":4,"kind":"short","prompt":"p","options":[],"answer":"ref","explanation":"","topic":"","source":"user","sessionId":null,"createdAt":1,"attempts":0,"lastVerdict":null,"inMistakes":false,"mistakeStreak":null}}"#
        let question = try LearningAPI.decode(QuizQuestion.self, data: data(one), status: 200)
        XCTAssertEqual(question.answer, "ref")
        XCTAssertNil(question.lastVerdict)
        XCTAssertFalse(question.inMistakes)
    }

    func testDecodesAGradeAndDescribesTheMistakeBook() throws {
        let reply = #"{"ok":true,"result":{"questionId":3,"verdict":"correct","score":1,"gradedBy":"rule","chosen":"B","correctAnswer":"B","explanation":"4","mistakeBook":"in","streak":1,"mastery":2}}"#
        let result = try LearningAPI.decode(QuizResult.self, data: data(reply), status: 200)
        XCTAssertEqual(result.chosen, "B")
        XCTAssertFalse(QuizText.book(result).isEmpty)
        let removed = #"{"ok":true,"result":{"questionId":3,"verdict":"correct","score":1,"gradedBy":"rule","correctAnswer":"B","explanation":"","mistakeBook":"removed","mastery":2}}"#
        let out = try LearningAPI.decode(QuizResult.self, data: data(removed), status: 200)
        XCTAssertNil(out.streak)
        XCTAssertNil(out.chosen)
        XCTAssertFalse(QuizText.book(out).isEmpty)
        let none = #"{"ok":true,"result":{"questionId":3,"verdict":"correct","score":1,"gradedBy":"rule","correctAnswer":"B","explanation":"","mistakeBook":"not-in","mastery":2}}"#
        XCTAssertEqual(QuizText.book(try LearningAPI.decode(QuizResult.self, data: data(none), status: 200)), "")
    }

    func testLettersAndVerdictText() {
        XCTAssertEqual((0..<4).map(QuizQuestion.letter), ["A", "B", "C", "D"])
        XCTAssertNotEqual(QuizText.verdict("correct"), QuizText.verdict("incorrect"))
        XCTAssertNotEqual(QuizText.verdict(nil), QuizText.verdict("partial"))
    }

    func testAnInvalidAnswerKeepsTheEngineMessage() {
        let reply = #"{"error":{"kind":"invalid","message":"answer with one option letter, A–D"}}"#
        XCTAssertThrowsError(try LearningAPI.decode(QuizResult.self, data: data(reply), status: 400)) { error in
            XCTAssertEqual(error.localizedDescription, "answer with one option letter, A–D")
        }
    }

    private func practice(_ target: String?, attempts: Int = 1, session: String = "study") -> QuizQuestion {
        QuizQuestion(
            id: 3, kind: "short", prompt: "2+2=?", options: [], answer: "4", explanation: "", topic: "",
            source: "user", attempts: attempts, lastVerdict: "incorrect", inMistakes: true, mistakeStreak: 0,
            reviewAt: 600_000, lastRating: "good", createdAt: 1, sessionId: session, writeTarget: target
        )
    }

    private func receipt(_ target: String?, id: Int = 3) -> QuizWrite.Receipt {
        .grade(QuizResult(
            questionId: id, verdict: "incorrect", score: 0, gradedBy: "rule", chosen: nil,
            correctAnswer: "4", explanation: "", mistakeBook: "in", streak: 0, mastery: 2, writeTarget: target
        ))
    }

    func testUnconfirmedWritesRequireAnExplicitCheckAndRetryTheFrozenRequestOnly() throws {
        for action in [QuizWrite.Action.answer("3"), .overrule(answer: "3", verdict: "correct"), .rate("good")] {
            let original = QuizWrite(question: practice("A"), action: action)
            var gate = QuizWriteGate()
            XCTAssertTrue(gate.begin(original))
            XCTAssertFalse(gate.awaitingConfirmation) // ordinary first send
            let ticket = try XCTUnwrap(gate.ticket)
            XCTAssertFalse(gate.beginCheck())
            XCTAssertFalse(gate.failed(URLError(.timedOut), ticket: ticket))
            XCTAssertTrue(gate.awaitingConfirmation)
            XCTAssertFalse(gate.beginRetry())
            XCTAssertFalse(gate.begin(QuizWrite(question: practice("B"), action: .answer("4"))))
            XCTAssertTrue(gate.beginCheck())
            XCTAssertFalse(gate.beginCheck())
            let check = try XCTUnwrap(gate.ticket)
            XCTAssertFalse(gate.accept(receipt("B"), ticket: ticket)) // late answer during check
            XCTAssertTrue(gate.didCheck(practice("A"), ticket: check))
            XCTAssertTrue(gate.awaitingConfirmation) // the first packet could still be in transit
            XCTAssertTrue(gate.beginRetry())
            XCTAssertTrue(gate.awaitingConfirmation && gate.isBusy) // don't flash the old grade or schedule
            XCTAssertEqual(gate.pending, original)
            XCTAssertFalse(gate.beginRetry())
            let retry = try XCTUnwrap(gate.ticket)
            XCTAssertNotEqual(retry, ticket)
            XCTAssertFalse(gate.failed(LearningError(kind: "conflict", message: "stale", status: 409), ticket: retry))
            XCTAssertFalse(gate.beginRetry()) // the check was consumed, not a standing retry permit
            XCTAssertTrue(gate.beginCheck())
            let checkedAgain = try XCTUnwrap(gate.ticket)
            XCTAssertTrue(gate.didCheck(practice("B", attempts: 2), ticket: checkedAgain))
            XCTAssertFalse(gate.beginRetry())
            XCTAssertEqual(gate.pending, original)
            XCTAssertEqual(gate.checked?.attempts, 2)
            XCTAssertEqual(gate.checked?.lastRating, "good")
            XCTAssertTrue(gate.awaitingConfirmation)
        }
    }

    func testReplacedQuestionLegacyAndReopenedLibraryCannotAuthorizeRetry() throws {
        for (before, after) in [
            (practice(nil), practice(nil)), (practice(nil), practice("B")),
            (practice(""), practice("")), (practice("A"), practice(nil)),
            (practice("A"), practice("B")), (practice("A"), practice("A", session: "other")),
        ] {
            var gate = QuizWriteGate()
            XCTAssertTrue(gate.begin(QuizWrite(question: before, action: .rate("good"))))
            let original = try XCTUnwrap(gate.ticket)
            XCTAssertFalse(gate.failed(LearningError(kind: "transport", message: "bad shape", status: 200), ticket: original))
            XCTAssertTrue(gate.beginCheck())
            let read = try XCTUnwrap(gate.ticket)
            let same = before.sessionId == after.sessionId
            XCTAssertEqual(gate.didCheck(after, ticket: read), same)
            XCTAssertEqual(gate.checked != nil, same)
            XCTAssertFalse(gate.beginRetry())
            XCTAssertFalse(gate.begin())
            XCTAssertTrue(gate.awaitingConfirmation)
        }
    }

    func testQuizExitInvalidatesReadAndWriteCallbacksWithoutAcquiringNewTarget() throws {
        var gate = QuizWriteGate()
        let request = QuizWrite(question: practice("A"), action: .answer("3"))
        XCTAssertTrue(gate.begin(request))
        let write = try XCTUnwrap(gate.ticket)
        gate.finish() // page left during send
        XCTAssertFalse(gate.accept(receipt("B"), ticket: write))
        XCTAssertTrue(gate.beginCheck())
        let read = try XCTUnwrap(gate.ticket)
        gate.finish() // page left during check
        XCTAssertFalse(gate.didCheck(practice("A"), ticket: read))
        XCTAssertFalse(gate.beginRetry())
        XCTAssertEqual(gate.pending, request)
    }

    func testQuizOnlyMatchingReceiptAdvancesAndInvalidAnswerStaysEditable() throws {
        let request = QuizWrite(question: practice("A"), action: .answer("3"))
        for wrong in [receipt("B", id: 4), receipt("A"), receipt(nil), receipt("")] {
            var gate = QuizWriteGate()
            XCTAssertTrue(gate.begin(request))
            let ticket = try XCTUnwrap(gate.ticket)
            XCTAssertFalse(gate.accept(wrong, ticket: ticket))
            XCTAssertTrue(gate.awaitingConfirmation)
            XCTAssertEqual(gate.pending, request)
        }
        var gate = QuizWriteGate()
        XCTAssertTrue(gate.begin(request))
        let first = try XCTUnwrap(gate.ticket)
        XCTAssertTrue(gate.failed(LearningError(kind: "invalid", message: "answer", status: 400), ticket: first))
        XCTAssertNil(gate.pending)
        XCTAssertTrue(gate.begin(request))
        let valid = try XCTUnwrap(gate.ticket)
        XCTAssertTrue(gate.accept(receipt("B"), ticket: valid))
        XCTAssertFalse(gate.accept(receipt("B"), ticket: valid))
        XCTAssertNil(gate.pending)
        XCTAssertTrue(gate.begin(QuizWrite(question: practice("B"), action: .answer("3")))) // deliberate redo
    }
}
