import Foundation
import Observation

// The learning plugin's routes (engine/plugins/learning): `POST /api/learning/<method>` with
// the parameters as a JSON object, answered with `{ ok: true, result }` or
// `{ error: { kind, message } }` and a matching HTTP status. docs/PLAN.md §9 lists them.
// The shapes below mirror engine/plugins/learning/store.mjs; times are milliseconds.

// The store caps each read at 200. One extra result tells us whether
// there is another page. Overlap one row to detect changed ordering.
struct LearningListWindow<Item: Identifiable & Equatable> {
    static var size: Int { 100 }
    private(set) var rows: [Item] = []
    private(set) var hasMore = false
    var nextOffset: Int { max(0, rows.count - 1) }
    var nextLimit: Int { Self.size + (rows.isEmpty ? 1 : 2) }

    mutating func take(_ incoming: [Item], appending: Bool) -> Bool {
        let skip = appending && !rows.isEmpty ? 1 : 0
        if skip == 1, incoming.first != rows.last { return false }
        let page = incoming.dropFirst(skip)
        let visible = page.prefix(Self.size)
        var ids = Set(appending ? rows.map(\.id) : [])
        guard visible.allSatisfy({ ids.insert($0.id).inserted }) else { return false }
        if !appending { rows.removeAll() }
        rows.append(contentsOf: visible)
        hasMore = page.count > Self.size
        return true
    }

    mutating func remove(_ id: Item.ID) { rows.removeAll { $0.id == id } }
}

struct LearningListSnapshot: Decodable, Equatable, Sendable {
    let total: Int
    let revision: String

    var clearParameters: [String: JSON] {
        ["expectedCount": .number(Double(total)), "expectedRevision": .string(revision)]
    }
}

struct LearningBatch<Item: Decodable & Sendable>: Decodable, Sendable {
    let items: [Item]
    let snapshot: LearningListSnapshot?

    init(_ items: [Item], snapshot: LearningListSnapshot? = nil) {
        self.items = items
        self.snapshot = snapshot
    }
}

/// Keep visible rows while refreshing them. A change at a page boundary
/// restarts the read once. A second change leaves the list intact for retry.
@MainActor
@Observable
final class LearningPages<Item: Identifiable & Equatable & Decodable & Sendable> {
    private var window = LearningListWindow<Item>()
    private var request: UUID?
    private(set) var loaded = false
    private(set) var error: String?
    private(set) var snapshot: LearningListSnapshot?
    private(set) var retryMore = false
    var rows: [Item] { window.rows }
    var hasMore: Bool { window.hasMore }
    var loading: Bool { request != nil }

    func reset() {
        request = nil
        snapshot = nil
        retryMore = false
        window = LearningListWindow()
        loaded = false
        error = nil
    }

    @discardableResult
    func load(more: Bool = false, fetch: @MainActor (Int, Int) async throws -> LearningBatch<Item>) async -> Bool {
        guard !more || (!loading && hasMore) else { return false }
        let ticket = UUID()
        request = ticket
        defer { if request == ticket { request = nil } }
        var next = more ? window : LearningListWindow()
        var stamp = more ? snapshot : nil
        var restarted = false
        let target = more ? 0 : rows.count
        let invalid = LearningError(kind: "conflict", message: String(localized: "列表已变化，请刷新后重试。"), status: 409)
        do {
            while true {
                let appending = !next.rows.isEmpty
                let batch = try await fetch(next.nextOffset, next.nextLimit)
                guard request == ticket, !Task.isCancelled else { return false }
                if (appending && stamp != batch.snapshot) || !next.take(batch.items, appending: appending) {
                    guard appending && !restarted else { throw invalid }
                    restarted = true
                    next = LearningListWindow()
                    continue
                }
                stamp = batch.snapshot
                if let stamp {
                    guard !stamp.revision.isEmpty, stamp.total >= next.rows.count,
                          (stamp.total > next.rows.count) == next.hasMore else { throw invalid }
                }
                if !next.hasMore || next.rows.count >= target { break }
            }
            window = next
            snapshot = stamp
            retryMore = false
            error = nil
            loaded = true
            return true
        } catch {
            guard request == ticket, !Task.isCancelled else { return false }
            retryMore = more
            self.error = error.localizedDescription
            loaded = true
            return false
        }
    }
}

struct LearningNotebook: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var title: String
    var noteCount: Int
    let createdAt: Double
    var updatedAt: Double
    let editIdentity: String?
    let editRevision: String?
}

struct LearningNote: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let notebookId: Int
    var title: String
    var body: String
    let createdAt: Double
    var updatedAt: Double
    let editRevision: String?
}

struct LearningSearchHit: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let notebookId: Int
    let title: String
    let excerpt: String
    let updatedAt: Double
    let editRevision: String?
}

/// Capture the original target at presentation, never by fetching today's row with an old integer ID.
struct LearningNoteDraft: Identifiable, Sendable {
    let id = UUID()
    let notebook: LearningNotebook
    let note: LearningNote?

    func saveRequest(title: String, body: String) -> (method: String, params: [String: JSON]) {
        var params = note.map { LearningAPI.editTarget($0.id, $0.editRevision) } ?? LearningAPI.noteParent(notebook)
        params["title"] = .string(title)
        params["body"] = .string(body)
        return (note == nil ? "notes.createChecked" : "notes.updateChecked", params)
    }
}

struct LearningSearchResult: Codable, Sendable {
    /// "fts" (trigram index), "like" (scan, for words under three characters), "none" (empty query).
    let mode: String
    let results: [LearningSearchHit]
}

/// One of the learner's long-term memories. Not a Bot's memory (ds-bot's MEMORY.md).
struct LearningMemory: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var content: String
    /// "user" or "agent".
    let source: String
    var tier: String? = nil
    var category: String? = nil
    var confidence: Double? = nil
    var evidence: [String]? = nil
    var editRevision: String? = nil
    let createdAt: Double
    var updatedAt: Double
}

struct LearningMemoryTrace: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let surface: String
    let kind: String
    let label: String
    let createdAt: Double
    let daysAgo: Int
}

struct LearningMemorySynthesis: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let summary: String
    let strengths: [String]
    let gaps: [String]
    let plan: [String]
    let traceCount: Int
    let createdAt: Double
}

struct LearningFlashcard: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let notebookId: Int
    let noteId: Int?
    let front: String
    let back: String
    let tags: String
    let createdAt: Double
}

struct LearningDeck: Decodable, Sendable {
    let items: [LearningFlashcard]
    let revision: String

    func target(in book: LearningNotebook) -> [String: JSON] {
        var params = LearningAPI.noteParent(book)
        params["expectedRevision"] = .string(revision)
        return params
    }
}

struct AnkiExport: Codable, Hashable, Sendable {
    let deck: String
    let count: Int
    let text: String
}

struct MasteryPathSummary: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let title: String
    let goal: String
    let status: String
    let totalNodes: Int
    let masteredNodes: Int
    let createdAt: Double
    let updatedAt: Double
    var editIdentity: String? = nil
    var editRevision: String? = nil
}

struct MasteryNode: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let pathId: Int
    let ordinal: Int
    let title: String
    let description: String
    let prerequisites: [Int]
    let status: String
    let masteryScore: Double
    let evidence: [String]
    let updatedAt: Double
}

struct MasteryPathDetail: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let title: String
    let goal: String
    let status: String
    let totalNodes: Int
    let masteredNodes: Int
    let nodes: [MasteryNode]
    let createdAt: Double
    let updatedAt: Double
    var editIdentity: String? = nil
    var editRevision: String? = nil
}

struct LearningVisual: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let sessionId: String?
    let title: String
    /// "html", "svg", "mermaid" or "chart".
    let kind: String
    /// Only present in `visuals.get`.
    let code: String?
    let summary: String
    let createdAt: Double
    var editRevision: String? = nil
}

struct SM2RatingResult: Codable, Hashable, Sendable {
    let questionId: Int
    let intervalDays: Double
    let ease: Double
    let streak: Int
    let lapses: Int
    let dueAt: Double
    let lastReviewAt: Double
    let reviewCount: Int
    let rating: String
    var writeTarget: String?
}

struct LearningStatus: Codable, Sendable {
    let schemaVersion: Int
    let latestSchemaVersion: Int
    /// "trigram" or "none".
    let search: String
}

struct LearningDeleted: Codable, Sendable { let deleted: Bool }
struct LearningCleared: Codable, Sendable { let deleted: Int }

// Milestone 2 + DeepTutor modes: learning modes, the memory-injection setting, the user's own skills.

/// The five learning modes. Each is a skill that ships with the engine
/// (engine/skills/learning-<mode>/SKILL.md); a session started in one is told its instructions.
enum LearningMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case qa, socratic, quiz, solve, mastery

    var id: String { rawValue }
    var skill: String { "learning-\(rawValue)" }

    var title: String {
        switch self {
        case .qa: String(localized: "普通问答")
        case .socratic: String(localized: "引导式学习")
        case .quiz: String(localized: "出题测验")
        case .solve: String(localized: "深度解题")
        case .mastery: String(localized: "掌握路径")
        }
    }

    var summary: String {
        switch self {
        case .qa: String(localized: "直接回答你的问题，结合知识库与可视化讲清楚原因，再确认你听懂了。")
        case .socratic: String(localized: "一次只问一个问题，一步步带你自己想出答案，不直接给答案。")
        case .quiz: String(localized: "五类题型自适应出题、即时批改并支持 SM-2 间隔复习与错题分析。")
        case .solve: String(localized: "拆解复杂题目、检索知识库并调用 Python 验算，输出严谨步骤与易错提示。")
        case .mastery: String(localized: "按知识图谱前置依赖拆分学习目标，逐个节点掌握并自动解锁下一关。")
        }
    }

    var systemImage: String {
        switch self {
        case .qa: "questionmark.bubble"
        case .socratic: "figure.walk"
        case .quiz: "checklist"
        case .solve: "function"
        case .mastery: "point.3.connected.trianglepath.dotted"
        }
    }
}

struct LearningSettings: Codable, Equatable, Sendable {
    /// Whether learning sessions get a few relevant learning memories each turn.
    var injectMemories: Bool
    var taskEndSkillProposals: Bool? = nil
    /// Whether the knowledge base uses Apple's sentence embedding (milestone 3). nil from an older engine.
    var appleEmbedding: Bool? = nil
    /// Whether deep research may search the web (milestone 5). nil from an older engine.
    var researchWeb: Bool? = nil
}

/// A session the app started in a learning mode. Only the DSH session id is kept.
struct LearningSessionMode: Codable, Hashable, Sendable {
    let sessionId: String
    let mode: LearningMode
    let updatedAt: Double
}

/// A session on the learning record (学习记录): its learning mode was ended, the conversation stays.
struct LearningHistoryEntry: Codable, Hashable, Sendable {
    let sessionId: String
    /// The mode it was in.
    let mode: LearningMode
    /// When the mode was ended, ms since 1970.
    let endedAt: Double
    var endedDate: Date { Date(timeIntervalSince1970: endedAt / 1000) }
}

/// One skill in `$DSH_HOME/skills`, the folder DSH loads the user's skills from.
struct LearningSkill: Codable, Identifiable, Hashable, Sendable {
    let name: String
    /// "bundle" (`<name>/SKILL.md`) or "file" (`<name>.md`).
    let kind: String
    let description: String
    let whenToUse: String?
    /// Created on the Skills page, so it can be edited and deleted there. Others are read-only here.
    let managed: Bool
    /// Has the frontmatter DSH needs; an invalid one is skipped by DSH.
    let valid: Bool
    /// Only in `skills.get`.
    let body: String?

    var id: String { name }
}

enum LearningSkillRules {
    /// The engine's rule (dsh-skill isSkillName): lowercase letters and digits in words joined by single hyphens.
    static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64, !name.hasPrefix("learning-") else { return false }
        return name.range(of: #"^[a-z0-9]+(-[a-z0-9]+)*$"#, options: .regularExpression) != nil
    }
}

/// What a learning route refused, or why it could not be reached.
struct LearningError: LocalizedError, Equatable, Sendable {
    /// The plugin's kind (invalid, not-found, conflict, unavailable, internal), or "transport".
    let kind: String
    let message: String
    let status: Int

    var errorDescription: String? { message }
}

/// The wire format, without any networking, so it can be tested on its own.
enum LearningAPI {
    // Old readers may omit revisions. A missing tag must never become an unconditional write.
    static func editTarget(_ id: Int, _ revision: String?) -> [String: JSON] {
        ["id": .number(Double(id)), "expectedRevision": revision.map(JSON.string) ?? .null]
    }

    static func noteParent(_ book: LearningNotebook) -> [String: JSON] {
        ["notebookId": .number(Double(book.id)), "expectedNotebook": book.editIdentity.map(JSON.string) ?? .null]
    }

    static func path(_ method: String) -> String { "api/learning/\(method)" }

    static func body(_ params: [String: JSON]) throws -> Data {
        try JSONEncoder().encode(JSON.object(params))
    }

    static func decode<T: Decodable>(_ type: T.Type, data: Data, status: Int) throws -> T {
        guard let reply = try? JSON.parse(data) else {
            throw LearningError(kind: "transport", message: String(localized: "学习数据返回了无法解析的响应（HTTP \(status)）"), status: status)
        }
        if status == 200, reply["ok"].bool == true {
            do {
                return try reply["result"].decode(T.self)
            } catch {
                throw LearningError(kind: "transport", message: String(localized: "学习数据的格式和 App 不一致"), status: status)
            }
        }
        let error = reply["error"]
        throw LearningError(
            kind: error["kind"].string ?? "transport",
            message: error["message"].string ?? String(localized: "学习数据请求失败（HTTP \(status)）"),
            status: status
        )
    }
}

/// Calls the learning routes over the engine's session (its cookie, its origin).
struct LearningClient: Sendable {
    let engine: EngineClient

    func call<T: Decodable>(_ method: String, _ params: [String: JSON] = [:], as type: T.Type = T.self, timeout: TimeInterval = 30) async throws -> T {
        var request = engine.request(engine.origin.appendingPathComponent(LearningAPI.path(method)))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try LearningAPI.body(params)
        request.timeoutInterval = timeout
        let (data, response) = try await engine.session.data(for: request)
        return try LearningAPI.decode(T.self, data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func notebooks() async throws -> [LearningNotebook] { try await call("notebooks.list") }
    func createNotebook(title: String) async throws -> LearningNotebook {
        try await call("notebooks.create", ["title": .string(title)])
    }
    func renameNotebook(_ book: LearningNotebook, title: String) async throws -> LearningNotebook {
        var params = LearningAPI.editTarget(book.id, book.editRevision)
        params["title"] = .string(title)
        return try await call("notebooks.updateChecked", params)
    }
    func deleteNotebook(_ book: LearningNotebook) async throws {
        _ = try await call("notebooks.deleteChecked", LearningAPI.editTarget(book.id, book.editRevision), as: LearningDeleted.self)
    }

    func notes(in book: LearningNotebook, offset: Int, limit: Int) async throws -> [LearningNote] {
        var params = LearningAPI.noteParent(book)
        params["limit"] = .number(Double(limit))
        params["offset"] = .number(Double(offset))
        return try await call("notes.list", params)
    }
    func note(_ hit: LearningSearchHit) async throws -> LearningNote {
        try await call("notes.get", LearningAPI.editTarget(hit.id, hit.editRevision))
    }
    func saveNote(_ draft: LearningNoteDraft, title: String, body: String) async throws -> LearningNote {
        let request = draft.saveRequest(title: title, body: body)
        return try await call(request.method, request.params)
    }
    func deleteNote(_ note: LearningNote) async throws {
        _ = try await call("notes.deleteChecked", LearningAPI.editTarget(note.id, note.editRevision), as: LearningDeleted.self)
    }
    func search(_ query: String, in book: LearningNotebook?) async throws -> LearningSearchResult {
        var params = book.map(LearningAPI.noteParent) ?? [:]
        params["query"] = .string(query)
        return try await call("notes.search", params)
    }

    func memories(offset: Int, limit: Int) async throws -> LearningBatch<LearningMemory> {
        let page: LearningBatch<LearningMemory> = try await call("memories.page", [
            "offset": .number(Double(offset)), "limit": .number(Double(limit)),
        ])
        guard page.snapshot != nil, page.items.allSatisfy({ $0.editRevision?.isEmpty == false }) else {
            throw LearningError(kind: "transport", message: String(localized: "学习数据的格式和 App 不一致"), status: 200)
        }
        return page
    }
    func addMemory(_ content: String) async throws -> LearningMemory {
        try await call("memories.create", ["content": .string(content), "source": "user"])
    }
    func updateMemory(_ memory: LearningMemory, content: String) async throws -> LearningMemory {
        var params = LearningAPI.editTarget(memory.id, memory.editRevision)
        params["content"] = .string(content)
        return try await call("memories.updateChecked", params)
    }
    func deleteMemory(_ memory: LearningMemory) async throws {
        _ = try await call("memories.deleteChecked", LearningAPI.editTarget(memory.id, memory.editRevision), as: LearningDeleted.self)
    }
    /// The count and the revision both come from the list the learner confirmed.
    func clearMemories(_ snapshot: LearningListSnapshot) async throws -> Int {
        try await call("memories.clearChecked", snapshot.clearParameters, as: LearningCleared.self).deleted
    }

    func settings() async throws -> LearningSettings { try await call("settings.get") }
    func setTaskEndSkillProposals(_ on: Bool) async throws -> LearningSettings {
        try await call("settings.update", ["taskEndSkillProposals": .bool(on)])
    }

    func setInjectMemories(_ on: Bool) async throws -> LearningSettings {
        try await call("settings.update", ["injectMemories": .bool(on)])
    }

    func sessionModes() async throws -> [LearningSessionMode] { try await call("sessions.list", ["limit": 200]) }
    /// The learning record: sessions whose mode was ended, most recently ended first.
    func learningHistory() async throws -> [LearningHistoryEntry] { try await call("sessions.history", ["limit": 200]) }
    /// Take a session off the learning record; the conversation is not touched.
    func hideFromHistory(_ sessionId: String) async throws {
        _ = try await call("sessions.hide", ["sessionId": .string(sessionId)], as: JSON.self)
    }
    func mode(of sessionId: String) async throws -> LearningSessionMode? {
        try await call("sessions.getMode", ["sessionId": .string(sessionId)], as: LearningSessionMode?.self)
    }
    /// Put a session in `mode`, or take it out of learning with nil (the conversation itself stays).
    @discardableResult
    func setMode(_ mode: LearningMode?, for sessionId: String) async throws -> LearningSessionMode? {
        try await call(
            "sessions.setMode",
            ["sessionId": .string(sessionId), "mode": mode.map { .string($0.rawValue) } ?? .null],
            as: LearningSessionMode?.self
        )
    }

    func skills() async throws -> [LearningSkill] { try await call("skills.list") }
    func skill(_ name: String) async throws -> LearningSkill { try await call("skills.get", ["name": .string(name)]) }
    func createSkill(name: String, description: String, whenToUse: String, body: String) async throws -> LearningSkill {
        try await call("skills.create", [
            "name": .string(name), "description": .string(description), "whenToUse": .string(whenToUse), "body": .string(body),
        ])
    }
    func updateSkill(name: String, description: String, whenToUse: String, body: String) async throws -> LearningSkill {
        try await call("skills.update", [
            "name": .string(name), "description": .string(description), "whenToUse": .string(whenToUse), "body": .string(body),
        ])
    }
    func deleteSkill(_ name: String) async throws {
        _ = try await call("skills.delete", ["name": .string(name)], as: LearningDeleted.self)
    }

    // DeepTutor L1-L3 Memory, Flashcards/Anki, Mastery DAG, Interactive Visuals & SM-2 Rating

    func memoryTraces(days: Int = 14, limit: Int = 30) async throws -> [LearningMemoryTrace] {
        try await call("memories.traces", ["days": .number(Double(days)), "limit": .number(Double(limit))])
    }
    func memorySynthesis() async throws -> LearningMemorySynthesis? {
        try await call("memories.synthesis", as: LearningMemorySynthesis?.self)
    }

    func flashcardCount(in book: LearningNotebook) async throws -> Int {
        try await call("flashcards.count", LearningAPI.noteParent(book))
    }
    func flashcards(in book: LearningNotebook) async throws -> LearningDeck {
        let deck: LearningDeck = try await call("flashcards.deck", LearningAPI.noteParent(book))
        guard !deck.revision.isEmpty, deck.items.allSatisfy({ $0.notebookId == book.id }) else {
            throw LearningError(kind: "transport", message: String(localized: "学习数据的格式和 App 不一致"), status: 200)
        }
        return deck
    }
    func createFlashcard(in book: LearningNotebook, front: String, back: String, tags: String = "") async throws -> LearningFlashcard {
        var params = LearningAPI.noteParent(book)
        params["front"] = .string(front)
        params["back"] = .string(back)
        params["tags"] = .string(tags)
        return try await call("flashcards.createChecked", params)
    }
    func deleteFlashcard(_ card: LearningFlashcard, in book: LearningNotebook, deck: LearningDeck) async throws {
        var params = deck.target(in: book)
        params["id"] = .number(Double(card.id))
        _ = try await call("flashcards.deleteChecked", params, as: LearningDeleted.self)
    }
    func exportAnki(in book: LearningNotebook, deck: LearningDeck) async throws -> AnkiExport {
        let result: AnkiExport = try await call("flashcards.exportAnkiChecked", deck.target(in: book))
        guard result.count == deck.items.count, !result.text.isEmpty else {
            throw LearningError(kind: "conflict", message: String(localized: "列表已变化，请刷新后重试。"), status: 409)
        }
        return result
    }

    func masteryPaths() async throws -> [MasteryPathSummary] { try await call("mastery.listChecked") }
    func masteryPath(_ path: MasteryPathSummary) async throws -> MasteryPathDetail {
        try await call("mastery.getChecked", [
            "id": .number(Double(path.id)), "expectedIdentity": path.editIdentity.map(JSON.string) ?? .null,
        ])
    }
    func updateMasteryNode(in path: MasteryPathDetail, ordinal: Int, status: String, masteryScore: Double) async throws -> MasteryPathDetail {
        var params = LearningAPI.editTarget(path.id, path.editRevision)
        params["ordinal"] = .number(Double(ordinal))
        params["status"] = .string(status)
        params["masteryScore"] = .number(masteryScore)
        return try await call("mastery.updateNodeChecked", params)
    }
    func deleteMasteryPath(_ path: MasteryPathSummary) async throws {
        _ = try await call("mastery.deleteChecked", LearningAPI.editTarget(path.id, path.editRevision), as: LearningDeleted.self)
    }

    func visuals(offset: Int, limit: Int) async throws -> [LearningVisual] {
        try await call("visuals.page", ["offset": .number(Double(offset)), "limit": .number(Double(limit))])
    }
    func visual(_ item: LearningVisual) async throws -> LearningVisual {
        try await call("visuals.getChecked", LearningAPI.editTarget(item.id, item.editRevision))
    }
    func deleteVisual(_ item: LearningVisual) async throws {
        _ = try await call("visuals.deleteChecked", LearningAPI.editTarget(item.id, item.editRevision), as: LearningDeleted.self)
    }

    func rateQuestion(_ question: QuizQuestion, rating: String) async throws -> SM2RatingResult {
        var params = Self.quizMutationTarget(question)
        params["rating"] = .string(rating)
        return try await call("quiz.rate", params)
    }
}
