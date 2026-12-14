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

    static func letter(_ index: Int) -> String { String(UnicodeScalar(UInt8(65 + index))) }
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
    func questions(mistakes: Bool = false, topic: String? = nil) async throws -> [QuizQuestion] {
        var params: [String: JSON] = ["mistakes": .bool(mistakes), "limit": 200]
        if let topic { params["topic"] = .string(topic) }
        return try await call("quiz.questions.list", params)
    }
    func question(_ id: Int, forPractice: Bool = false) async throws -> QuizQuestion {
        var params: [String: JSON] = ["id": .number(Double(id))]
        if forPractice { params["writeTarget"] = .bool(true) }
        return try await call("quiz.questions.get", params)
    }
    func quizTopics() async throws -> [QuizTopic] { try await call("quiz.topics") }
    func deleteQuestion(_ id: Int) async throws {
        _ = try await call("quiz.questions.delete", ["id": .number(Double(id))], as: LearningDeleted.self)
    }
    func answer(_ question: QuizQuestion, with answer: String) async throws -> QuizResult {
        var params = Self.quizMutationTarget(question)
        params["answer"] = .string(answer)
        params["tzOffset"] = Self.tzOffset
        return try await call("quiz.answer", params)
    }
    /// The learner overrules the grade of their last answer.
    func overrule(_ question: QuizQuestion, answer: String, as verdict: String) async throws -> QuizResult {
        var params = Self.quizMutationTarget(question)
        params["answer"] = .string(answer)
        params["judged"] = .string(verdict)
        params["gradedBy"] = "user"
        params["tzOffset"] = Self.tzOffset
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
    @State private var questions: [QuizQuestion] = []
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
                } else if questions.isEmpty {
                    if showMistakes {
                        Text("错题本是空的。").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("题库里还没有题目。").font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(questions) { question in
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
                }
            }
        }
        .groupedList()
        .navigationTitle("题库与错题本")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingPhotoQuiz, onDismiss: { Task { await load() } }) {
            NavigationStack { PhotoQuizPage() }
        }
        .sheet(item: $practicing, onDismiss: { Task { await load() } }) { question in
            NavigationStack { QuizPracticePage(questionId: question.id) }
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

    private func load() async {
        do {
            questions = try await client.questions(mistakes: showMistakes)
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
        loaded = true
    }

    private func delete(_ question: QuizQuestion) async {
        Haptics.firm()
        do {
            try await client.deleteQuestion(question.id)
            questions.removeAll { $0.id == question.id }
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

/// Prevents overlapping submissions, corrections and ratings in one practice view.
struct QuizWriteGate {
    private(set) var isBusy = false

    mutating func begin() -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        return true
    }

    mutating func finish() { isBusy = false }
}

/// One question: answer it, see the grade and the explanation, overrule a short-answer grade.
/// In 今日复习 (`onNext`) it is one of a row: 「下一题」 instead of 「再做一次」.
struct QuizPracticePage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let questionId: Int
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
                answerInputSection(question)
                if let result {
                    gradeResultSection(question: question, result: result)
                    sm2RatingSection(question: question)
                    if question.kind == "short" || question.kind == "blank" {
                        Section {
                            if result.verdict != "correct" { Button("其实我答对了") { Task { await overrule("correct") } }.disabled(writes.isBusy) }
                            if result.verdict != "incorrect" { Button("其实我答错了") { Task { await overrule("incorrect") } }.disabled(writes.isBusy) }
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
            ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                if result == nil {
                    Button("提交") { Task { await submit() } }.disabled(writes.isBusy || !canSubmit)
                } else if let onNext {
                    Button("下一题") { onNext() }.disabled(writes.isBusy)
                } else {
                    Button("再做一次") {
                        result = nil; sm2Result = nil; choice = nil; multiChoice = []; boolChoice = nil; text = ""
                    }.disabled(writes.isBusy)
                }
            }
        }
        .task {
            do { question = try await client.question(questionId, forPractice: true) } catch { app.showToast(error.localizedDescription, tone: .warning); dismiss() }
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
            let book = QuizText.book(result)
            if sm2Result == nil, !book.isEmpty { Text(book).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            if (question.kind == "short" || question.kind == "blank") && result.gradedBy == "rule" {
                Text("按关键词规则判分；若意思正确但措辞不同，可在下面改判。")
            }
        }
    }

    private func sm2RatingSection(question: QuizQuestion) -> some View {
        let options: [(id: String, title: String, color: Color)] = [
            ("again", "重来", .red),
            ("hard", "困难", .orange),
            ("good", "良好", .blue),
            ("easy", "简单", .green),
        ]
        return Section {
            HStack(spacing: 8) {
                ForEach(options, id: \.id) { opt in
                    let active = sm2Result?.rating == opt.id
                    Button {
                        Task { await rateSM2(question.id, rating: opt.id) }
                    } label: {
                        Text(opt.title)
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(active ? opt.color.opacity(0.22) : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                            .foregroundStyle(active ? opt.color : .primary)
                    }
                    .buttonStyle(.plain)
                    .disabled(writes.isBusy || active)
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
            Text("按回忆难度点选后，系统会用 SM-2 算法精确安排下一次复习间隔。")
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

    private func submit() async {
        guard let question, result == nil, canSubmit, writes.begin() else { return }
        defer { writes.finish() }
        let answer: String
        switch question.kind {
        case "choice": answer = QuizQuestion.letter(choice ?? 0)
        case "multi": answer = multiChoice.sorted().map(QuizQuestion.letter).joined(separator: ",")
        case "boolean": answer = (boolChoice == true) ? "true" : "false"
        default: answer = text
        }
        do {
            let response = try await client.answer(question, with: answer)
            acceptWriteTarget(response.writeTarget)
            result = response
            submitted = answer
            onResult?(response)
            if response.verdict == "correct" { Haptics.select() } else { Haptics.firm() }
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func rateSM2(_ id: Int, rating: String) async {
        guard let question, question.id == id, result?.questionId == id,
              sm2Result?.rating != rating, writes.begin() else { return }
        defer { writes.finish() }
        do {
            let response = try await client.rateQuestion(question, rating: rating)
            acceptWriteTarget(response.writeTarget)
            sm2Result = response
            Haptics.select()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func overrule(_ verdict: String) async {
        guard let question, let previous = result, previous.questionId == question.id,
              previous.verdict != verdict, writes.begin() else { return }
        defer { writes.finish() }
        do {
            let response = try await client.overrule(question, answer: submitted, as: verdict)
            acceptWriteTarget(response.writeTarget)
            result = response
            sm2Result = nil
            onResult?(response)
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func acceptWriteTarget(_ next: String?) {
        // Don't clear a real snapshot or request another one on a transport error:
        // the previous request may already have changed the practice record.
        if let next { question?.writeTarget = next }
    }
}
