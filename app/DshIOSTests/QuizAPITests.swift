import XCTest
@testable import DshIOS

/// The question bank's wire format (Learning/QuizViews.swift), against replies shaped like
/// engine/plugins/learning/store.mjs sends. No engine runs here.
final class QuizAPITests: XCTestCase {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    private func bankQuestion(_ id: Int) -> QuizQuestion {
        QuizQuestion(
            id: id, kind: "short", prompt: "q\(id)", options: [], answer: nil, explanation: nil,
            topic: "review", source: "user", attempts: 1, lastVerdict: "incorrect",
            inMistakes: true, mistakeStreak: 0, createdAt: 1
        )
    }

    func testReviewAndBankKeepSelectionBoundToThePresentedQuestion() throws {
        var first = bankQuestion(1)
        var second = bankQuestion(2)
        XCTAssertFalse(first.matchesSelection(first))
        XCTAssertEqual(first.selection["expectedRevision"], .null)
        first.writeTarget = "first"
        second.writeTarget = "second"
        var changed = first
        changed.writeTarget = "new"
        XCTAssertFalse(first.matchesSelection(changed))
        changed = second
        changed.writeTarget = first.writeTarget
        XCTAssertFalse(first.matchesSelection(changed))
        XCTAssertEqual(first.selection["id"], .number(1))
        XCTAssertEqual(first.selection["expectedRevision"], .string("first"))
        var session = QuizReviewSession()
        XCTAssertTrue(session.take(QuizReview(now: 1, due: 2, total: 2, dueTimes: [0, 0], questions: [first, second])))
        XCTAssertTrue(try XCTUnwrap(session.currentQuestion).matchesSelection(first))
        session.record(id: first.id, verdict: "correct")
        session.advance(id: first.id)
        XCTAssertTrue(try XCTUnwrap(session.currentQuestion).matchesSelection(second))
    }

    func testQuizBankPagesIncludeOldestQuestionAndRejectChangedOverlap() {
        var page = QuizBankWindow()
        let bank = (1...220).map { bankQuestion($0) }
        XCTAssertTrue(page.take(Array(bank.prefix(101)), appending: false))
        XCTAssertEqual(page.questions.count, 100)
        XCTAssertEqual(page.nextOffset, 99)
        XCTAssertTrue(page.hasMore)
        XCTAssertFalse(page.take(Array(bank[100...201]), appending: true))
        XCTAssertFalse(page.take([bank[99], bank[0]], appending: true))
        XCTAssertEqual(page.questions.count, 100)
        XCTAssertTrue(page.take(Array(bank[99...200]), appending: true))
        XCTAssertTrue(page.hasMore)
        XCTAssertTrue(page.take(Array(bank[199...]), appending: true))
        XCTAssertEqual(page.questions, bank)
        XCTAssertFalse(page.hasMore)
        XCTAssertTrue(page.take(Array(bank.prefix(100)), appending: false))
        XCTAssertFalse(page.hasMore)
        page.remove(100)
        XCTAssertEqual(page.questions.last?.id, 99)
        XCTAssertEqual(page.nextOffset, 98)
    }

    func testQuizReviewRequiresAnEmptyPlanAndCountsOnlyFinalVerdictsAcrossBatches() {
        func plan(_ ids: [Int], due: Int) -> QuizReview {
            QuizReview(now: 1000, due: due, total: 220, dueTimes: [], questions: ids.map { bankQuestion($0) })
        }
        var session = QuizReviewSession()
        XCTAssertTrue(session.needsPlan)
        XCTAssertFalse(session.take(plan([], due: 1)))
        XCTAssertFalse(session.take(plan([1, 1], due: 2)))
        XCTAssertFalse(session.take(plan([1, 2], due: 1)))
        for start in [1, 101, 201] {
            let ids = Array(start...min(start + 99, 220))
            XCTAssertTrue(session.take(plan(ids, due: 221 - start)))
            XCTAssertFalse(session.take(plan([], due: 0)))
            for id in ids {
                XCTAssertEqual(session.current, id)
                XCTAssertEqual(session.position, "\(id)/220")
                session.advance(id: id) // no receipt
                XCTAssertEqual(session.current, id)
                session.record(id: id, verdict: "incorrect")
                if id != 202 { session.record(id: id, verdict: "correct") }
                session.advance(id: id)
                session.advance(id: id) // late double tap
                XCTAssertEqual(session.completed, id)
            }
            XCTAssertFalse(session.isFinished)
            XCTAssertTrue(session.needsPlan)
        }
        XCTAssertFalse(session.take(plan([], due: 5)))
        XCTAssertTrue(session.take(plan([], due: 0)))
        XCTAssertTrue(session.isFinished)
        XCTAssertNil(session.current)
        XCTAssertEqual(session.completed, 220)
        XCTAssertEqual(session.correct, 219)
    }

    func testQuizOnlyOneRatingPerAnswerIncludingFollowingAnOverride() throws {
        var gate = QuizWriteGate()
        let rating = SM2RatingResult(questionId: 3, intervalDays: 3, ease: 2.5, streak: 0, lapses: 0, dueAt: 123,
                                     lastReviewAt: 1, reviewCount: 1, rating: "good", writeTarget: "B")
        XCTAssertTrue(gate.begin(QuizWrite(question: practice("A"), action: .rate("good"))))
        let ticket = try XCTUnwrap(gate.ticket)
        XCTAssertTrue(gate.accept(.rating(rating), ticket: ticket))
        XCTAssertTrue(gate.hasRated)
        XCTAssertFalse(gate.begin(QuizWrite(question: practice("B"), action: .rate("easy"))))
        XCTAssertTrue(gate.begin(QuizWrite(question: practice("B"), action: .overrule(answer: "3", verdict: "correct"))))
        let override = try XCTUnwrap(gate.ticket)
        let grade = QuizResult(questionId: 3, verdict: "correct", score: 1, gradedBy: "user", chosen: nil,
                               correctAnswer: "4", explanation: "", mistakeBook: "removed", streak: nil, mastery: 3, writeTarget: "C")
        XCTAssertTrue(gate.accept(.grade(grade), ticket: override))
        XCTAssertFalse(gate.begin(QuizWrite(question: practice("C"), action: .rate("easy"))))
        XCTAssertTrue(gate.begin(QuizWrite(question: practice("C"), action: .answer("3"))))
        let next = try XCTUnwrap(gate.ticket)
        XCTAssertTrue(gate.accept(receipt("D"), ticket: next))
        XCTAssertFalse(gate.hasRated)
        XCTAssertTrue(gate.begin(QuizWrite(question: practice("D"), action: .rate("easy"))))
    }

    func testQuizSourceAppearsOnlyInDetailAndChangesInvalidateChecks() throws {
        let reply = #"{"ok":true,"result":{"id":3,"kind":"short","prompt":"p","options":[],"answer":"a","explanation":"","topic":"","source":"user","sourceRef":"textbook §4","createdAt":1,"attempts":0,"lastVerdict":null,"inMistakes":false,"mistakeStreak":null}}"#
        let detail = try LearningAPI.decode(QuizQuestion.self, data: data(reply), status: 200)
        XCTAssertEqual(detail.sourceRef, "textbook §4")
        var changed = detail
        changed.sourceRef = nil
        XCTAssertNil(QuizRecordCheck(original: detail, current: changed))
        XCTAssertNotNil(QuizRecordCheck(original: detail, current: detail))
    }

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
