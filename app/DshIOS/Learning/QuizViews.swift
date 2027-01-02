import SwiftUI

// Settings → 学习 → 题库与错题本 (milestone 4). The model writes and grades questions in a quiz
// session through the engine's `learning_quiz` tool; here the learner sees the bank, redoes
// the questions in the mistake book, and can overrule a grade. Grading is the engine's
// (engine/plugins/learning/quiz.mjs). Only system styles; not looked at on a device yet.

struct QuizQuestion: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    /// "choice", "multi", "boolean", "blank" or "short".
    let kind: String
    let prompt: String
    let options: [String]
    /// Only when asked for (`quiz.questions.get`).
    let answer: String?
    let explanation: String?
    let topic: String
    let source: String
    var difficulty: String? = nil
    var knowledgePoint: String? = nil
    /// Plain text supplied by the author. Shown only after grading.
    var sourceRef: String? = nil
    let attempts: Int
    /// "correct", "partial", "incorrect" or nil.
    let lastVerdict: String?
    let inMistakes: Bool
    /// Correct answers in a row since it went into the mistake book.
    let mistakeStreak: Int?
    /// When a question in the mistake book is next up for review (ms since 1970); nil out of it.
    var reviewAt: Double?
    var ease: Double? = nil
    var intervalDays: Double? = nil
    var lapses: Int? = nil
    var lastRating: String? = nil
    let createdAt: Double
    /// The conversation it was asked in; a Bot's or a group's names it in the list (batch 2).
    var sessionId: String?
    var writeTarget: String?

    /// A row can be replaced while the review sheet or delete dialog is visible.
    var selection: [String: JSON] { LearningAPI.editTarget(id, writeTarget) }

    func matchesSelection(_ other: QuizQuestion) -> Bool {
        guard let writeTarget, !writeTarget.isEmpty else { return false }
        return id == other.id && writeTarget == other.writeTarget
    }

    static func letter(_ index: Int) -> String { String(UnicodeScalar(UInt8(65 + index))) }
}

typealias QuizBankWindow = LearningListWindow<QuizQuestion>

extension LearningListWindow where Item == QuizQuestion {
    var questions: [Item] { rows }
}

struct QuizTopic: Codable, Hashable, Sendable {
    let topic: String
    let questions: Int
    let mistakes: Int
}

struct QuizResult: Codable, Hashable, Sendable {
    let questionId: Int
    let verdict: String
    let score: Double
    let gradedBy: String
    let chosen: String?
    let correctAnswer: String
    let explanation: String
    /// "added", "in", "removed" or "not-in".
    let mistakeBook: String
    let streak: Int?
    let mastery: Int
    /// Its next review, while it stays in the mistake book (D53).
    var dueAt: Double?
    /// Right, but before its review day: it did not count.
    var early: Bool?
    /// Next write snapshot, absent when paired with an older engine.
    var writeTarget: String?
}

extension LearningClient {
    func questions(mistakes: Bool = false, topic: String? = nil, offset: Int = 0, limit: Int = 200) async throws -> [QuizQuestion] {
        var params: [String: JSON] = ["mistakes": .bool(mistakes), "limit": .number(Double(limit)), "offset": .number(Double(offset))]
        if let topic { params["topic"] = .string(topic) }
        return try await call("quiz.questions.page", params)
    }
    func question(_ id: Int, forPractice: Bool = false) async throws -> QuizQuestion {
        var params: [String: JSON] = ["id": .number(Double(id))]
        if forPractice { params["writeTarget"] = .bool(true) }
        return try await call("quiz.questions.get", params)
    }
    func quizTopics() async throws -> [QuizTopic] { try await call("quiz.topics") }
    func practiceQuestion(_ selected: QuizQuestion) async throws -> QuizQuestion {
        let detail: QuizQuestion = try await call("quiz.questions.getChecked", selected.selection)
        guard selected.matchesSelection(detail) else {
            throw LearningError(kind: "conflict", message: String(localized: "题目不一致，无法核对记录。"), status: 409)
        }
        return detail
    }
    func deleteQuestion(_ selected: QuizQuestion) async throws {
        _ = try await call("quiz.questions.deleteChecked", selected.selection, as: LearningDeleted.self)
    }
    func answer(_ question: QuizQuestion, with answer: String, tzOffset: JSON) async throws -> QuizResult {
        var params = Self.quizMutationTarget(question)
        params["answer"] = .string(answer)
        params["tzOffset"] = tzOffset
        return try await call("quiz.answer", params)
    }
    /// The learner overrules the grade of their last answer.
    func overrule(_ question: QuizQuestion, answer: String, as verdict: String, tzOffset: JSON) async throws -> QuizResult {
        var params = Self.quizMutationTarget(question)
        params["answer"] = .string(answer)
        params["judged"] = .string(verdict)
        params["gradedBy"] = "user"
        params["tzOffset"] = tzOffset
        return try await call("quiz.answer", params)
    }

    static func quizMutationTarget(_ question: QuizQuestion) -> [String: JSON] {
        var params: [String: JSON] = ["id": .number(Double(question.id))]
        if let writeTarget = question.writeTarget { params["writeTarget"] = .string(writeTarget) }
        return params
    }
}

enum QuizText {
    static func kind(_ kind: String) -> String {
        switch kind {
        case "choice": String(localized: "单选")
        case "multi": String(localized: "多选")
        case "boolean": String(localized: "判断")
        case "blank": String(localized: "填空")
        default: String(localized: "简答")
        }
    }

    static func kindTitle(_ kind: String?) -> String {
        switch kind {
        case "choice": String(localized: "单选题")
        case "multi": String(localized: "多选题")
        case "boolean": String(localized: "判断题")
        case "blank": String(localized: "填空题")
        default: String(localized: "简答题")
        }
    }

    static func difficulty(_ difficulty: String?) -> String? {
        switch difficulty {
        case "easy": String(localized: "简单")
        case "hard": String(localized: "较难")
        default: nil
        }
    }

    static func verdict(_ verdict: String?) -> String {
        switch verdict {
        case "correct": String(localized: "答对")
        case "partial": String(localized: "部分正确")
        case "incorrect": String(localized: "答错")
        default: String(localized: "未作答")
        }
    }

    static func rating(_ rating: String) -> String {
        switch rating {
        case "again": String(localized: "重来")
        case "hard": String(localized: "困难")
        case "good": String(localized: "良好")
        case "easy": String(localized: "简单")
        default: rating
        }
    }

    static func reviewInterval(_ days: Double) -> String {
        if days < 1.0 / 24.0 {
            return String(localized: "约 \(max(1, Int((days * 1_440).rounded()))) 分钟后")
        }
        if days < 1 {
            return String(localized: "约 \(Int((days * 24).rounded())) 小时后")
        }
        return String(localized: "\(Int(days.rounded())) 天后")
    }

    static func book(_ result: QuizResult) -> String {
        switch result.mistakeBook {
        case "added":
            return String(localized: "已加入错题本，明天复习。")
        case "removed":
            return String(localized: "连续答对 \(result.mastery) 次，已移出错题本。")
        case "in":
            guard let due = result.dueAt else {
                return String(localized: "还在错题本里（已连续答对 \(result.streak ?? 0)/\(result.mastery) 次）。")
            }
            if result.early == true {
                return String(localized: "还没到复习时间，这次不计入，\(day(due))再复习。")
            }
            return String(localized: "还在错题本里（已连续答对 \(result.streak ?? 0)/\(result.mastery) 次），\(day(due))再复习。")
        default:
            return ""
        }
    }

    /// 「今天」「明天」 or the date, for a review day (ms since 1970).
    static func day(_ ms: Double) -> String {
        let date = Date(timeIntervalSince1970: ms / 1000)
        if date <= .now || Calendar.current.isDateInToday(date) { return String(localized: "今天") }
        if Calendar.current.isDateInTomorrow(date) { return String(localized: "明天") }
        return date.formatted(.dateTime.month().day())
    }

    /// When a question in the mistake book is next up: 「今天复习」 once due, else its day.
    static func review(_ ms: Double) -> String {
        Date(timeIntervalSince1970: ms / 1000) <= .now ? String(localized: "今天复习") : String(localized: "\(day(ms))复习")
    }
}

struct QuizBankPage: View {
    @Environment(AppModel.self) private var app

    /// The Bot or group a question was asked by, when it came from the Bot team.
    private func askedIn(_ question: QuizQuestion) -> String? {
        guard let sessionId = question.sessionId else { return nil }
        let team = app.botTeam
        switch team.route(ofSession: sessionId) {
        case .bot(let id)?: return team.bot(id)?.name
        case .room(let id)?: return team.room(id).map { team.name(of: $0) }
        case nil: return nil
        }
    }
    @State private var showMistakes = true
    @State private var page = QuizBankWindow()
    @State private var showingMistakes = true
    @State private var fetch: UUID?
    @State private var loaded = false
    @State private var loadError: String?
    @State private var showingPhotoQuiz = false
    @State private var practicing: QuizQuestion?
    @State private var deleting: QuizQuestion?

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        List {
            Section {
                Button { showingPhotoQuiz = true } label: { Label("拍照批改", systemImage: "camera.viewfinder") }
            }
            Section {
                Picker("显示", selection: $showMistakes) {
                    Text("错题本").tag(true)
                    Text("全部题目").tag(false)
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("在「出题测验」模式里做的题会自动存进题库。答错的题进入错题本，第二天复习，之后隔 3 天、7 天各复习一次，到时间都答对就移出；没到复习时间答对不计入。")
            }
            Section {
                if !loaded {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.red)
                    Button("重试") { Task { await load() } }.disabled(fetch != nil)
                } else if page.questions.isEmpty {
                    if showMistakes {
                        Text("错题本是空的。").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("题库里还没有题目。").font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(page.questions) { question in
                        Button { practicing = question } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(question.prompt).foregroundStyle(.primary).lineLimit(3)
                                HStack(spacing: 8) {
                                    Text(QuizText.kind(question.kind))
                                    if let diff = QuizText.difficulty(question.difficulty) { Text(diff) }
                                    if !question.topic.isEmpty { Text(question.topic) }
                                    if let kp = question.knowledgePoint, !kp.isEmpty, kp != question.topic { Text(kp) }
                                    if let from = askedIn(question) { Text(verbatim: from) }
                                    Text(QuizText.verdict(question.lastVerdict))
                                    if let streak = question.mistakeStreak { Text("连对 \(streak)") }
                                    if let reviewAt = question.reviewAt { Text(verbatim: QuizText.review(reviewAt)) }
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions { Button("删除", role: .destructive) { deleting = question } }
                    }
                    if page.hasMore {
                        Button { Task { await load(more: true) } } label: {
                            HStack {
                                Text("加载更多")
                                if fetch != nil { ProgressView() }
                            }
                        }.disabled(fetch != nil)
                    }
                }
            }
        }
        .groupedList()
        .navigationTitle("题库与错题本")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingPhotoQuiz, onDismiss: { Task { await load() } }) {
            NavigationStack { PhotoQuizPage() }
        }
        .sheet(item: $practicing, onDismiss: { Task { await load(keepPages: true) } }) { question in
            NavigationStack { QuizPracticePage(selected: question) }
        }
        .confirmationDialog(
            "删除这道题？",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { question in
            Button("删除题目和作答记录", role: .destructive) { Task { await delete(question) } }
        }
        .task(id: showMistakes) { await load() }
        .refreshable { await load() }
    }

    private func load(more: Bool = false, keepPages: Bool = false) async {
        if more && (fetch != nil || !page.hasMore || showingMistakes != showMistakes) { return }
        let ticket = UUID()
        let mistakes = showMistakes
        fetch = ticket
        if showingMistakes != mistakes {
            page = QuizBankWindow()
            showingMistakes = mistakes
            loaded = false
        }
        defer { if fetch == ticket { fetch = nil } }
        do {
            // Keep the rows visible while returning from practice. Rebuild the
            // loaded range off-screen since the answer can move or remove a row.
            let target = keepPages ? page.questions.count : 0
            var next = more ? page : QuizBankWindow()
            repeat {
                let append = !next.questions.isEmpty
                let results = try await client.questions(mistakes: mistakes, offset: next.nextOffset,
                                                         limit: next.nextLimit)
                guard !Task.isCancelled, fetch == ticket, showMistakes == mistakes else { return }
                if !next.take(results, appending: append) {
                    if append { await load(); return }
                    throw LearningError(kind: "conflict", message: String(localized: "题目不一致，无法核对记录。"), status: 409)
                }
            } while next.hasMore && next.questions.count < target
            page = next
            loadError = nil
        } catch {
            guard !Task.isCancelled, fetch == ticket, showMistakes == mistakes else { return }
            if more || (keepPages && !page.questions.isEmpty) {
                app.showToast(error.localizedDescription, tone: .warning)
                return
            }
            loadError = error.localizedDescription
        }
        loaded = true
    }

    private func delete(_ question: QuizQuestion) async {
        Haptics.firm()
        do {
            try await client.deleteQuestion(question)
            guard showingMistakes == showMistakes, page.questions.contains(where: { question.matchesSelection($0) }) else { return }
            fetch = nil
            page.remove(question.id)
            if page.questions.isEmpty && page.hasMore { await load() }
        } catch let error as LearningError where error.kind == "conflict" || error.kind == "not-found" {
            app.showToast(String(localized: "列表已变化，请刷新后重试。"), tone: .warning)
            await load(keepPages: true)
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

/// Freeze one user intent, including the old concurrency token and grading time zone.
/// The token protects a write. It never proves who committed a change.
struct QuizWrite: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case answer(String)
        case overrule(answer: String, verdict: String)
        case rate(String)
    }

    enum Receipt: Sendable {
        case grade(QuizResult)
        case rating(SM2RatingResult)
    }

    let question: QuizQuestion
    let action: Action
    let tzOffset = LearningClient.tzOffset

    func send(using client: LearningClient) async throws -> Receipt {
        switch action {
        case .answer(let answer):
            return .grade(try await client.answer(question, with: answer, tzOffset: tzOffset))
        case .overrule(let answer, let verdict):
            return .grade(try await client.overrule(question, answer: answer, as: verdict, tzOffset: tzOffset))
        case .rate(let rating):
            return .rating(try await client.rateQuestion(question, rating: rating))
        }
    }

    func accepts(_ receipt: Receipt) -> Bool {
        func matches(_ id: Int, _ next: String?) -> Bool {
            guard id == question.id else { return false }
            guard let target = question.writeTarget else { return true } // legacy engine
            guard let next else { return false }
            return !next.isEmpty && next != target
        }
        switch (action, receipt) {
        case (.answer, .grade(let grade)):
            return matches(grade.questionId, grade.writeTarget)
        case (.overrule(_, let verdict), .grade(let grade)):
            return grade.gradedBy == "user" && grade.verdict == verdict && matches(grade.questionId, grade.writeTarget)
        case (.rate(let rating), .rating(let result)):
            return result.rating == rating && matches(result.questionId, result.writeTarget)
        default:
            return false
        }
    }
}

/// Read-only summary from one practice snapshot. Never keep the new token or use a
/// matching answer, rating, count or timestamp to claim that our request succeeded.
struct QuizRecordCheck {
    let attempts: Int
    let lastVerdict: String?
    let lastRating: String?
    let reviewAt: Double?
    let canRetry: Bool

    init?(original: QuizQuestion, current: QuizQuestion) {
        guard original.id == current.id, original.sessionId == current.sessionId,
              original.createdAt == current.createdAt, original.source == current.source,
              original.kind == current.kind, original.prompt == current.prompt, original.options == current.options,
              original.answer == current.answer, original.explanation == current.explanation,
              original.topic == current.topic, original.knowledgePoint == current.knowledgePoint, original.sourceRef == current.sourceRef,
              original.difficulty == current.difficulty else { return nil }
        attempts = current.attempts
        lastVerdict = current.lastVerdict
        lastRating = current.lastRating
        reviewAt = current.reviewAt
        // The original packet could still be in transit. Only the same *checked*
        // write can race it safely: the store accepts at most one of the two.
        if let target = original.writeTarget {
            canRetry = !target.isEmpty && target == current.writeTarget
        } else {
            canRetry = false
        }
    }
}

/// One request at a time. A lost response ends the flight but not the pending intent.
struct QuizWriteGate {
    private(set) var ticket: UUID?
    private(set) var pending: QuizWrite?
    private(set) var checked: QuizRecordCheck?
    private(set) var hasRated = false
    private var checking = false
    private var retrying = false
    var isBusy: Bool { ticket != nil }
    var awaitingConfirmation: Bool { pending != nil && (!isBusy || checking || retrying) }

    mutating func begin(_ request: QuizWrite? = nil) -> Bool {
        guard !isBusy, pending == nil else { return false }
        if let request, case .rate = request.action, hasRated { return false }
        pending = request
        ticket = UUID()
        return true
    }

    mutating func beginCheck() -> Bool {
        guard !isBusy, pending != nil else { return false }
        checked = nil
        checking = true
        ticket = UUID()
        return true
    }

    mutating func didCheck(_ current: QuizQuestion, ticket: UUID) -> Bool {
        guard self.ticket == ticket, checking, let pending else { return false }
        finish()
        checked = QuizRecordCheck(original: pending.question, current: current)
        return checked != nil
    }

    mutating func beginRetry() -> Bool {
        guard !isBusy, pending != nil, checked?.canRetry == true else { return false }
        checked = nil
        retrying = true
        ticket = UUID()
        return true
    }

    mutating func accept(_ receipt: QuizWrite.Receipt, ticket: UUID) -> Bool {
        guard self.ticket == ticket, !checking, let pending else { return false }
        finish()
        guard pending.accepts(receipt) else { return false }
        switch pending.action {
        case .answer: hasRated = false
        case .rate: hasRated = true
        case .overrule: break
        }
        self.pending = nil
        return true
    }

    /// Only a definite rejection of the initial request returns to ordinary editing.
    mutating func failed(_ error: Error, ticket: UUID) -> Bool {
        guard self.ticket == ticket, !checking, pending != nil else { return false }
        defer { finish() }
        guard !retrying, let failure = error as? LearningError,
              failure.status == 400, failure.kind == "invalid" else { return false }
        pending = nil
        return true
    }

    mutating func finish() {
        ticket = nil
        checking = false
        retrying = false
        checked = nil
    }
}

/// One question: answer it, see the grade and the explanation, overrule a short-answer grade.
/// In 今日复习 (`onNext`) it is one of a row: 「下一题」 instead of 「再做一次」.
struct QuizPracticePage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let selected: QuizQuestion
    private var questionId: Int { selected.id }
    /// "2/5" in a review.
    var position: String?
    /// Each grade, an overruled one included.
    var onResult: ((QuizResult) -> Void)?
    var onNext: (() -> Void)?
    @State private var question: QuizQuestion?
    @State private var choice: Int?
    @State private var multiChoice: Set<Int> = []
    @State private var boolChoice: Bool?
    @State private var text = ""
    @State private var result: QuizResult?
    @State private var sm2Result: SM2RatingResult?
    @State private var submitted = ""
    @State private var writes = QuizWriteGate()

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        Form {
            if let question {
                Section {
                    Text(question.prompt)
                    if let kp = question.knowledgePoint, !kp.isEmpty {
                        Text("知识点：\(kp)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if writes.awaitingConfirmation, let pending = writes.pending {
                    confirmationSection(pending.action)
                }
                answerInputSection(question).disabled(writes.awaitingConfirmation)
                if let result, !writes.awaitingConfirmation {
                    gradeResultSection(question: question, result: result)
                    if !writes.hasRated || sm2Result != nil { sm2RatingSection(question: question) }
                    if question.kind == "short" || question.kind == "blank" {
                        Section {
                            if result.verdict != "correct" { Button("其实我答对了") { overrule("correct") }.disabled(writes.isBusy) }
                            if result.verdict != "incorrect" { Button("其实我答错了") { overrule("incorrect") }.disabled(writes.isBusy) }
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("完成") { writes.finish(); dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                if writes.awaitingConfirmation {
                    if writes.isBusy { ProgressView() }
                } else if result == nil {
                    Button("提交") { submit() }.disabled(writes.isBusy || !canSubmit)
                } else if let onNext {
                    Button("下一题") {
                        if !writes.isBusy, writes.pending == nil { onNext() }
                    }.disabled(writes.isBusy)
                } else {
                    Button("再做一次") {
                        guard !writes.isBusy, writes.pending == nil else { return }
                        result = nil; sm2Result = nil; submitted = ""; choice = nil; multiChoice = []; boolChoice = nil; text = ""
                    }.disabled(writes.isBusy)
                }
            }
        }
        .task {
            // A reappearance must not refresh a stale token behind a pending action.
            guard question == nil, writes.begin(), let ticket = writes.ticket else { return }
            defer { if writes.ticket == ticket { writes.finish() } }
            do {
                let loaded = try await client.practiceQuestion(selected)
                guard writes.ticket == ticket, !Task.isCancelled else { return }
                question = loaded
            } catch let error as LearningError where error.kind == "conflict" || error.kind == "not-found" {
                guard writes.ticket == ticket, !Task.isCancelled else { return }
                app.showToast(String(localized: "列表已变化，请刷新后重试。"), tone: .warning)
                dismiss()
            } catch {
                guard writes.ticket == ticket, !Task.isCancelled else { return }
                app.showToast(error.localizedDescription, tone: .warning)
                dismiss()
            }
        }
        .onDisappear { writes.finish() }
    }

    private func confirmationSection(_ action: QuizWrite.Action) -> some View {
        Section {
            switch action {
            case .answer:
                Text("作答尚未确认。")
            case .overrule(_, let verdict):
                Text("改判为“\(QuizText.verdict(verdict))”的操作尚未确认。")
            case .rate(let rating):
                Text("SM-2 评分“\(QuizText.rating(rating))”尚未确认。")
            }
            Button("核对练习记录") { checkRecord() }.disabled(writes.isBusy)
            if let record = writes.checked {
                Text("作答记录：\(record.attempts) 条，最近一次：\(QuizText.verdict(record.lastVerdict))")
                if let rating = record.lastRating {
                    Text("已记录的 SM-2 评分：\(QuizText.rating(rating))")
                }
                if let reviewAt = record.reviewAt {
                    if reviewAt > 0 {
                        let due = Date(timeIntervalSince1970: reviewAt / 1000)
                        Text("下次复习：\(due.formatted(date: .abbreviated, time: .shortened))")
                    } else {
                        Text("今天复习")
                    }
                }
                if record.canRetry {
                    Button("重试原操作") {
                        if writes.beginRetry() { sendPending() }
                    }
                }
            }
        } footer: {
            Text("记录不能证明本次提交成功。请先核对，不要重复提交。点“完成”可退出。")
        }
    }

    @ViewBuilder
    private func answerInputSection(_ question: QuizQuestion) -> some View {
        Section {
            switch question.kind {
            case "choice":
                ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                    Button { choice = index } label: {
                        HStack {
                            Text("\(QuizQuestion.letter(index)). \(option)").foregroundStyle(.primary)
                            Spacer()
                            if choice == index { Image(systemName: "checkmark") }
                        }
                    }
                    .disabled(writes.isBusy || result != nil)
                }
            case "multi":
                ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                    let selected = multiChoice.contains(index)
                    Button {
                        if selected { multiChoice.remove(index) } else { multiChoice.insert(index) }
                    } label: {
                        HStack {
                            Image(systemName: selected ? "checkmark.square.fill" : "square")
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                            Text("\(QuizQuestion.letter(index)). \(option)").foregroundStyle(.primary)
                            Spacer()
                        }
                    }
                    .disabled(writes.isBusy || result != nil)
                }
            case "boolean":
                ForEach([(true, "正确"), (false, "错误")], id: \.0) { value, label in
                    Button { boolChoice = value } label: {
                        HStack {
                            Text(label).foregroundStyle(.primary)
                            Spacer()
                            if boolChoice == value { Image(systemName: "checkmark") }
                        }
                    }
                    .disabled(writes.isBusy || result != nil)
                }
            case "blank":
                TextField("填写答案", text: $text)
                    .disabled(writes.isBusy || result != nil)
            default:
                TextField("你的答案", text: $text, axis: .vertical).lineLimit(2...6).disabled(writes.isBusy || result != nil)
            }
        } footer: {
            if question.kind == "multi" && result == nil {
                Text("多选题：可选择多个选项。")
            }
        }
    }

    private func gradeResultSection(question: QuizQuestion, result: QuizResult) -> some View {
        Section {
            Text(QuizText.verdict(result.verdict)).font(.headline)
            LabeledContent("参考答案") {
                Text(question.kind == "boolean" ? (result.correctAnswer == "true" ? "正确" : "错误") : result.correctAnswer)
            }
            if !result.explanation.isEmpty { Text(result.explanation).font(.callout) }
            if let ref = question.sourceRef, !ref.isEmpty {
                LabeledContent("来源") { Text(verbatim: ref).textSelection(.enabled) }
            }
            let book = QuizText.book(result)
            if sm2Result == nil, !book.isEmpty { Text(book).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            if (question.kind == "short" || question.kind == "blank") && result.gradedBy == "rule" {
                if question.kind == "blank" {
                    Text("填空题按参考答案及其备选写法判分。意思相同的答案可以手动改判。")
                } else {
                    Text("简答题按关键词估分。请对照参考答案，必要时手动改判。")
                }
            }
        }
    }

    private func sm2RatingSection(question: QuizQuestion) -> some View {
        let options: [(id: String, color: Color)] = [
            ("again", .red),
            ("hard", .orange),
            ("good", .blue),
            ("easy", .green),
        ]
        return Section {
            HStack(spacing: 8) {
                ForEach(options, id: \.id) { opt in
                    let active = sm2Result?.rating == opt.id
                    Button {
                        rateSM2(question.id, rating: opt.id)
                    } label: {
                        Text(QuizText.rating(opt.id))
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(active ? opt.color.opacity(0.22) : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                            .foregroundStyle(active ? opt.color : .primary)
                    }
                    .buttonStyle(.plain)
                    .disabled(writes.isBusy || writes.hasRated)
                }
            }
            if let sm2 = sm2Result {
                let intervalText = QuizText.reviewInterval(sm2.intervalDays)
                Text("SM-2 已排期：\(intervalText)复习 · 记忆系数 \(String(format: "%.2f", sm2.ease)) · 连对 \(sm2.streak)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("SM-2 间隔记忆反馈")
        } footer: {
            Text("每次作答可评一次回忆难度。评分后按 SM-2 安排复习，未评分则沿用错题本计划。")
        }
    }

    private var title: String {
        let kind = QuizText.kindTitle(question?.kind)
        return position.map { "\(kind) \($0)" } ?? kind
    }

    private var canSubmit: Bool {
        switch question?.kind {
        case "choice": choice != nil
        case "multi": !multiChoice.isEmpty
        case "boolean": boolChoice != nil
        default: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func submit() {
        guard let question, result == nil, canSubmit else { return }
        let answer: String
        switch question.kind {
        case "choice": answer = QuizQuestion.letter(choice ?? 0)
        case "multi": answer = multiChoice.sorted().map(QuizQuestion.letter).joined(separator: ",")
        case "boolean": answer = (boolChoice == true) ? "true" : "false"
        default: answer = text
        }
        start(.answer(answer))
    }

    private func rateSM2(_ id: Int, rating: String) {
        guard question?.id == id, result?.questionId == id, !writes.hasRated else { return }
        start(.rate(rating))
    }

    private func overrule(_ verdict: String) {
        guard let previous = result, previous.questionId == question?.id, previous.verdict != verdict else { return }
        start(.overrule(answer: submitted, verdict: verdict))
    }

    private func start(_ action: QuizWrite.Action) {
        guard let question, question.id == questionId,
              writes.begin(QuizWrite(question: question, action: action)) else { return }
        sendPending()
    }

    private func sendPending() {
        guard let request = writes.pending, let ticket = writes.ticket else { return }
        Task { @MainActor in
            guard writes.ticket == ticket else { return }
            do {
                let receipt = try await request.send(using: client)
                guard writes.accept(receipt, ticket: ticket) else { return }
                switch receipt {
                case .grade(let grade):
                    if let next = grade.writeTarget { question?.writeTarget = next }
                    result = grade
                    sm2Result = nil
                    if case .answer(let answer) = request.action {
                        submitted = answer
                        if grade.verdict == "correct" { Haptics.select() } else { Haptics.firm() }
                    }
                    onResult?(grade)
                case .rating(let rating):
                    if let next = rating.writeTarget { question?.writeTarget = next }
                    sm2Result = rating
                    Haptics.select()
                }
            } catch {
                if writes.failed(error, ticket: ticket) {
                    app.showToast(error.localizedDescription, tone: .warning)
                }
            }
        }
    }

    private func checkRecord() {
        guard writes.beginCheck(), let ticket = writes.ticket else { return }
        Task { @MainActor in
            guard writes.ticket == ticket else { return }
            do {
                let current = try await client.question(questionId, forPractice: true)
                guard writes.ticket == ticket else { return }
                if !writes.didCheck(current, ticket: ticket) {
                    app.showToast(String(localized: "题目不一致，无法核对记录。"), tone: .warning)
                }
            } catch {
                guard writes.ticket == ticket else { return }
                writes.finish()
                app.showToast(String(localized: "刷新失败，请重试"), tone: .warning)
            }
        }
    }
}
