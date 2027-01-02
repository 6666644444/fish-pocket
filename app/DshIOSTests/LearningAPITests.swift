import XCTest
@testable import DshIOS

/// The learning routes' wire format (Learning/LearningAPI.swift), checked against replies shaped
/// like engine/plugins/learning/index.mjs sends. No engine runs here.
final class LearningAPITests: XCTestCase {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    func testMemoryPageDecodesTotalAndRevisionInsteadOfUsingVisibleCount() throws {
        let reply = #"{"ok":true,"result":{"items":[{"id":235,"content":"计划","source":"user","createdAt":1,"updatedAt":1,"editRevision":"row-1"}],"snapshot":{"total":235,"revision":"list-1"}}}"#
        let batch = try LearningAPI.decode(LearningBatch<LearningMemory>.self, data: data(reply), status: 200)
        let target = try XCTUnwrap(batch.snapshot)
        XCTAssertEqual(target.total, 235)
        XCTAssertEqual(target.clearParameters["expectedCount"]?.int, 235)
        XCTAssertEqual(target.clearParameters["expectedRevision"]?.string, "list-1")
        let row = try XCTUnwrap(batch.items.first)
        let edit = LearningAPI.editTarget(row.id, row.editRevision)
        XCTAssertEqual(edit["expectedRevision"]?.string, "row-1")
        XCTAssertNotEqual(row.editRevision, target.revision)
    }

    @MainActor
    func testPagedLearningListsKeepAllRowsAndRejectAnOutdatedConfirmation() async {
        let pages = LearningPages<LearningMemory>()
        let records = (1...235).map {
            LearningMemory(id: $0, content: "m\($0)", source: "user", createdAt: 1, updatedAt: 1)
        }
        var revision = "before"
        var offsets: [Int] = []
        let read: @MainActor (Int, Int) async -> LearningBatch<LearningMemory> = { offset, limit in
            offsets.append(offset)
            return LearningBatch(Array(records.dropFirst(offset).prefix(limit)),
                                 snapshot: .init(total: records.count, revision: revision))
        }
        await pages.load(fetch: read)
        let original = pages.snapshot
        XCTAssertEqual(original?.total, 235)
        XCTAssertEqual(pages.rows.count, 100)
        XCTAssertTrue(pages.hasMore)
        await pages.load(more: true) { _, _ in throw URLError(.timedOut) }
        XCTAssertNotNil(pages.error)
        XCTAssertTrue(pages.retryMore)
        XCTAssertEqual(pages.rows.count, 100)
        await pages.load(more: pages.retryMore, fetch: read)
        XCTAssertEqual(pages.rows.count, 200)
        XCTAssertFalse(pages.retryMore)
        await pages.load(more: true, fetch: read)
        XCTAssertEqual(offsets, [0, 99, 199])
        XCTAssertEqual(pages.rows, records)
        XCTAssertFalse(pages.hasMore)
        offsets.removeAll()
        await pages.load(fetch: read)
        XCTAssertEqual(offsets, [0, 99, 199])
        XCTAssertEqual(pages.rows, records)
        pages.reset()
        await pages.load(fetch: read)
        revision = "after"
        offsets.removeAll()
        await pages.load(more: true, fetch: read)
        XCTAssertEqual(offsets, [99, 0])
        XCTAssertEqual(pages.rows.count, 100)
        XCTAssertNotEqual(pages.snapshot, original)
        XCTAssertEqual(pages.snapshot?.revision, "after")
        XCTAssertNil(pages.error)
    }

    @MainActor
    func testPageRefreshWinsOverLateReadAndInvalidTotalKeepsVisibleRows() async {
        let pages = LearningPages<LearningMemory>()
        let row = LearningMemory(id: 1, content: "new", source: "user", createdAt: 1, updatedAt: 1)
        let current = LearningListSnapshot(total: 1, revision: "current")
        let stale = await pages.load { _, _ in
            await pages.load { _, _ in LearningBatch([row], snapshot: current) }
            return LearningBatch([], snapshot: .init(total: 0, revision: "stale"))
        }
        XCTAssertFalse(stale)
        XCTAssertEqual(pages.snapshot, current)
        XCTAssertEqual(pages.rows, [row])
        let invalid = await pages.load { _, _ in
            LearningBatch([row], snapshot: .init(total: 200, revision: "wrong count"))
        }
        XCTAssertFalse(invalid)
        XCTAssertNotNil(pages.error)
        XCTAssertFalse(pages.loading)
        XCTAssertEqual(pages.rows, [row])
        XCTAssertEqual(pages.snapshot, current)
        pages.reset()
        XCTAssertTrue(pages.rows.isEmpty)
        XCTAssertNil(pages.snapshot)
        XCTAssertFalse(pages.loaded)
    }

    func testPathIsUnderApiLearning() {
        XCTAssertEqual(LearningAPI.path("notes.search"), "api/learning/notes.search")
    }

    func testBodyEncodesParametersAsAnObject() throws {
        let body = try LearningAPI.body(["query": "函数", "notebookId": 3])
        let decoded = try JSON.parse(body)
        XCTAssertEqual(decoded["query"].string, "函数")
        XCTAssertEqual(decoded["notebookId"].int, 3)
    }

    func testDecodesNotebooks() throws {
        let reply = #"{"ok":true,"result":[{"id":1,"title":"高中数学","noteCount":2,"createdAt":1001,"updatedAt":1764000000123}]}"#
        let books = try LearningAPI.decode([LearningNotebook].self, data: data(reply), status: 200)
        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(books[0].id, 1)
        XCTAssertEqual(books[0].title, "高中数学")
        XCTAssertEqual(books[0].noteCount, 2)
        XCTAssertEqual(books[0].updatedAt, 1_764_000_000_123)
    }

    func testDecodesSearchResultWithMode() throws {
        let reply = #"{"ok":true,"result":{"mode":"like","results":[{"id":7,"notebookId":1,"title":"二次函数","excerpt":"…二次函数的图像…","updatedAt":5}]}}"#
        let found = try LearningAPI.decode(LearningSearchResult.self, data: data(reply), status: 200)
        XCTAssertEqual(found.mode, "like")
        XCTAssertEqual(found.results.map(\.id), [7])
        XCTAssertEqual(found.results[0].excerpt, "…二次函数的图像…")
    }

    func testNoteDraftWritesOnlyTheOriginalRevisionOrParent() throws {
        let book = try LearningAPI.decode(LearningNotebook.self, data: data(
            #"{"ok":true,"result":{"id":2,"title":"笔记","noteCount":1,"createdAt":1,"updatedAt":1,"editIdentity":"parent","editRevision":"contents"}}"#
        ), status: 200)
        let note = try LearningAPI.decode(LearningNote.self, data: data(
            #"{"ok":true,"result":{"id":7,"notebookId":2,"title":"力","body":"旧","createdAt":1,"updatedAt":1,"editRevision":"original"}}"#
        ), status: 200)
        let edit = LearningNoteDraft(notebook: book, note: note).saveRequest(title: "力", body: "F = m·a")
        XCTAssertEqual(edit.method, "notes.updateChecked")
        XCTAssertEqual(edit.params, ["id": 7, "expectedRevision": "original", "title": "力", "body": "F = m·a"])
        let add = LearningNoteDraft(notebook: book, note: nil).saveRequest(title: "新", body: "🧪")
        XCTAssertEqual(add.method, "notes.createChecked")
        XCTAssertEqual(add.params, ["notebookId": 2, "expectedNotebook": "parent", "title": "新", "body": "🧪"])
    }

    func testLegacyNoteNeverFallsBackToAnUnconditionalSave() throws {
        let book = try LearningAPI.decode(LearningNotebook.self, data: data(
            #"{"ok":true,"result":{"id":2,"title":"笔记","noteCount":1,"createdAt":1,"updatedAt":1}}"#
        ), status: 200)
        let note = try LearningAPI.decode(LearningNote.self, data: data(
            #"{"ok":true,"result":{"id":7,"notebookId":2,"title":"力","body":"旧","createdAt":1,"updatedAt":1}}"#
        ), status: 200)
        let edit = LearningNoteDraft(notebook: book, note: note).saveRequest(title: "力", body: "新")
        XCTAssertEqual(edit.method, "notes.updateChecked")
        XCTAssertEqual(edit.params["expectedRevision"], JSON.null)
        XCTAssertEqual(LearningAPI.noteParent(book)["expectedNotebook"], JSON.null)
    }

    func testDecodesMemoryAndClearCount() throws {
        let memory = try LearningAPI.decode(
            LearningMemory.self,
            data: data(#"{"ok":true,"result":{"id":4,"content":"喜欢先看例题","source":"user","createdAt":1,"updatedAt":2}}"#),
            status: 200
        )
        XCTAssertEqual(memory.content, "喜欢先看例题")
        XCTAssertEqual(memory.source, "user")
        let cleared = try LearningAPI.decode(LearningCleared.self, data: data(#"{"ok":true,"result":{"deleted":3}}"#), status: 200)
        XCTAssertEqual(cleared.deleted, 3)
    }

    func testRouteErrorKeepsKindMessageAndStatus() {
        let reply = #"{"error":{"kind":"not-found","message":"no notebook 42"}}"#
        XCTAssertThrowsError(try LearningAPI.decode(LearningNotebook.self, data: data(reply), status: 404)) { error in
            XCTAssertEqual(error as? LearningError, LearningError(kind: "not-found", message: "no notebook 42", status: 404))
            XCTAssertEqual(error.localizedDescription, "no notebook 42")
        }
    }

    func testUnparseableReplyIsATransportError() {
        XCTAssertThrowsError(try LearningAPI.decode([LearningNote].self, data: data("<html>502</html>"), status: 502)) { error in
            let failure = error as? LearningError
            XCTAssertEqual(failure?.kind, "transport")
            XCTAssertEqual(failure?.status, 502)
        }
    }

    func testOkWithTheWrongShapeIsATransportError() {
        let reply = #"{"ok":true,"result":{"unexpected":true}}"#
        XCTAssertThrowsError(try LearningAPI.decode([LearningNotebook].self, data: data(reply), status: 200)) { error in
            XCTAssertEqual((error as? LearningError)?.kind, "transport")
        }
    }

    func testSuccessBodyWithAnErrorStatusIsNotTakenAsSuccess() {
        let reply = #"{"ok":true,"result":[]}"#
        XCTAssertThrowsError(try LearningAPI.decode([LearningNotebook].self, data: data(reply), status: 500))
    }

    // Milestone 2

    func testModesMatchTheEngineSkills() {
        XCTAssertEqual(LearningMode.allCases.map(\.rawValue), ["qa", "socratic", "quiz", "solve", "mastery"])
        XCTAssertEqual(LearningMode.allCases.map(\.skill), ["learning-qa", "learning-socratic", "learning-quiz", "learning-solve", "learning-mastery"])
        for mode in LearningMode.allCases {
            XCTAssertFalse(mode.title.isEmpty)
            XCTAssertFalse(mode.summary.isEmpty)
        }
    }

    func testDecodesDeepTutorModels() throws {
        let pathReply = #"{"ok":true,"result":{"id":1,"title":"微积分","goal":"掌握导数与积分","status":"active","totalNodes":2,"masteredNodes":1,"nodes":[{"id":10,"pathId":1,"ordinal":1,"title":"极限","description":"ε-δ 定义","prerequisites":[],"status":"mastered","masteryScore":1.0,"evidence":["答对3题"],"updatedAt":1},{"id":11,"pathId":1,"ordinal":2,"title":"导数","description":"瞬时变化率","prerequisites":[1],"status":"available","masteryScore":0.0,"evidence":[],"updatedAt":2}],"createdAt":1,"updatedAt":2}}"#
        let path = try LearningAPI.decode(MasteryPathDetail.self, data: data(pathReply), status: 200)
        XCTAssertEqual(path.nodes.count, 2)
        XCTAssertEqual(path.nodes[1].prerequisites, [1])

        let sm2Reply = #"{"ok":true,"result":{"questionId":3,"intervalDays":3,"ease":2.5,"streak":1,"lapses":0,"dueAt":1700000000,"lastReviewAt":1699000000,"reviewCount":1,"rating":"good"}}"#
        let sm2 = try LearningAPI.decode(SM2RatingResult.self, data: data(sm2Reply), status: 200)
        XCTAssertEqual(sm2.intervalDays, 3)
        XCTAssertEqual(sm2.rating, "good")

        let ankiReply = ##"{"ok":true,"result":{"deck":"DeepTutor::数学","count":1,"text":"#separator:tab\nQ\tA\ttag\n"}}"##
        let anki = try LearningAPI.decode(AnkiExport.self, data: data(ankiReply), status: 200)
        XCTAssertEqual(anki.count, 1)
    }

    func testDeckTargetBindsTheDisplayedRevisionAndNotebookIdentity() throws {
        let notebook = LearningNotebook(id: 42, title: "笔记", noteCount: 0, createdAt: 0, updatedAt: 0,
                                        editIdentity: "identity", editRevision: "book")
        let reply = #"{"ok":true,"result":{"items":[{"id":1,"notebookId":42,"front":"Q","back":"A","tags":"","createdAt":1}],"revision":"deck"}}"#
        let deck = try LearningAPI.decode(LearningDeck.self, data: data(reply), status: 200)
        XCTAssertEqual(deck.items.first?.notebookId, notebook.id)
        let params = deck.target(in: notebook)
        XCTAssertEqual(params["notebookId"]?.int, 42)
        XCTAssertEqual(params["expectedNotebook"]?.string, "identity")
        XCTAssertEqual(params["expectedRevision"]?.string, "deck")
        let text = "#separator:tab\n#html:true\n&#35;include &lt;vector&gt;\t答案<br>第二行\tC++\n"
        let document = AnkiTextDocument(AnkiExport(deck: "DeepTutor::笔记", count: 1, text: text))
        XCTAssertEqual(document.data, data(text))
    }

    func testDecodesSettings() throws {
        let settings = try LearningAPI.decode(LearningSettings.self, data: data(#"{"ok":true,"result":{"injectMemories":false}}"#), status: 200)
        XCTAssertEqual(settings, LearningSettings(injectMemories: false))
    }

    func testDecodesSessionModesAndANullMode() throws {
        let reply = #"{"ok":true,"result":[{"sessionId":"s-1","mode":"socratic","announced":null,"updatedAt":9}]}"#
        let modes = try LearningAPI.decode([LearningSessionMode].self, data: data(reply), status: 200)
        XCTAssertEqual(modes, [LearningSessionMode(sessionId: "s-1", mode: .socratic, updatedAt: 9)])
        let none = try LearningAPI.decode(LearningSessionMode?.self, data: data(#"{"ok":true,"result":null}"#), status: 200)
        XCTAssertNil(none)
    }

    func testAnUnknownModeIsATransportError() {
        let reply = #"{"ok":true,"result":{"sessionId":"s","mode":"lecture","updatedAt":1}}"#
        XCTAssertThrowsError(try LearningAPI.decode(LearningSessionMode?.self, data: data(reply), status: 200)) { error in
            XCTAssertEqual((error as? LearningError)?.kind, "transport")
        }
    }

    func testClearingAModeSendsNull() throws {
        let body = try JSON.parse(LearningAPI.body(["sessionId": "s", "mode": .null]))
        XCTAssertEqual(body["sessionId"].string, "s")
        guard case .null = body["mode"] else { return XCTFail("mode should be null, got \(body["mode"])") }
        XCTAssertTrue(body.object.keys.contains("mode"))
    }

    func testDecodesSkillsWithAndWithoutOptionalFields() throws {
        let list = #"{"ok":true,"result":[{"name":"agent-made","kind":"bundle","description":"d","managed":false,"valid":true},{"name":"exam-review","kind":"bundle","description":"复习","whenToUse":"考前","managed":true,"valid":true}]}"#
        let skills = try LearningAPI.decode([LearningSkill].self, data: data(list), status: 200)
        XCTAssertEqual(skills.map(\.name), ["agent-made", "exam-review"])
        XCTAssertNil(skills[0].whenToUse)
        XCTAssertNil(skills[0].body)
        XCTAssertFalse(skills[0].managed)
        XCTAssertEqual(skills[1].whenToUse, "考前")
        let one = ##"{"ok":true,"result":{"name":"exam-review","kind":"bundle","description":"复习","managed":true,"valid":true,"body":"# 复习\n问我三个问题"}}"##
        XCTAssertEqual(try LearningAPI.decode(LearningSkill.self, data: data(one), status: 200).body, "# 复习\n问我三个问题")
    }

    func testSkillConflictKeepsTheEngineMessage() {
        let reply = #"{"error":{"kind":"conflict","message":"a skill or file named exam-review already exists"}}"#
        XCTAssertThrowsError(try LearningAPI.decode(LearningSkill.self, data: data(reply), status: 409)) { error in
            XCTAssertEqual((error as? LearningError)?.kind, "conflict")
            XCTAssertEqual((error as? LearningError)?.status, 409)
        }
    }

    func testSkillNameRulesMatchTheEngine() {
        for name in ["ab", "a-b", "exam-review", "a1", "x"] { XCTAssertTrue(LearningSkillRules.isValidName(name), name) }
        for name in ["", "a--b", "-a", "a-", "A", "a_b", "中文", "learning-mine", String(repeating: "a", count: 65)] {
            XCTAssertFalse(LearningSkillRules.isValidName(name), name)
        }
    }
}
