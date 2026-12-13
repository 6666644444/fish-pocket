import SwiftUI

/// Native SwiftUI dashboard for upstream `@kanadego/dsh-heartbeat` (`POST /api/heartbeat`).
struct ChatHeartbeatSettings: View {
    @Environment(AppModel.self) private var app
    @State private var status: JSON?
    @State private var config: JSON?
    @State private var focus: JSON?
    @State private var bili: JSON?
    @State private var loading = true
    @State private var busy = false
    @State private var error: String?
    @State private var showingBiliQR = false

    // Editable rhythm settings synced to upstream `config.set`
    @State private var intervalMin = 60
    @State private var maxDailySend = 10
    @State private var quietStart = "01:00"
    @State private var quietEnd = "08:00"
    @State private var timeInjectMin = 25
    @State private var concludeSilentTurn = true
    @State private var statusbar = false
    @State private var idleMode = false
    @State private var psyEnabled = false

    var body: some View {
        List {
            if let error {
                Section {
                    Text(verbatim: error).foregroundStyle(Palette.removed)
                    Button("重试") { Task { await load() } }
                }
                .groupedRow()
                // A failed optional RPC must not hide the local opt-out controls.
                botBindingsSection
            } else if loading {
                Section { ProgressView().frame(maxWidth: .infinity) }.groupedRow()
            } else {
                statusSection
                focusSection
                botBindingsSection
                browseAndBiliSection
                memoryAndBooksSection
                rhythmSection
            }
        }
        .groupedList()
        .scrollDismissesKeyboard(.interactively)
        .task { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $showingBiliQR, onDismiss: { Task { await load() } }) {
            NavigationStack { HeartbeatBiliQRSheet() }
        }
    }

    private var statusSection: some View {
        Section("运行状态") {
            let sentToday = status?["sentToday"].int ?? status?["sent"]["today"].int ?? 0
            let cap = status?["maxDailySend"].int ?? maxDailySend
            LabeledContent("今日主动开口", value: "\(sentToday) / \(cap)")
            if let last = status?["lastBeat"]["at"].string ?? status?["lastBeatAt"].string, !last.isEmpty {
                LabeledContent("上次心跳", value: shortTimestamp(last))
            }
            if let outcome = status?["lastBeat"]["outcome"].string ?? status?["lastOutcome"].string, !outcome.isEmpty {
                LabeledContent("上次结果", value: outcome)
            }
            if let seeds = status?["activeSeeds"].int ?? status?["seeds"]["active"].int {
                LabeledContent("活跃素材", value: "\(seeds) 条")
            }
            Button("刷新状态") { Task { await load() } }.disabled(busy)
        }
        .groupedRow()
    }

    private var focusSection: some View {
        let paused = focus?["active"].bool == true || (focus?["until"].string?.isEmpty == false)
        return Section {
            if paused {
                LabeledContent("专注模式", value: focus?["untilLabel"].string ?? focus?["until"].string ?? "暂停中")
                Button("立即恢复心跳") { Task { await runAction { _ = try await app.client.heartbeatRPC("focus.resume") } } }
                    .disabled(busy)
            } else {
                HStack(spacing: 10) {
                    focusChip("暂停 1 小时", minutes: 60)
                    focusChip("暂停 3 小时", minutes: 180)
                    focusChip("暂停 8 小时", minutes: 480)
                }
                .buttonStyle(.bordered)
            }
        } header: {
            Text("专注模式（临时静音）")
        } footer: {
            Text("开启期间心跳零消耗、绝不主动打扰。")
        }
        .groupedRow()
    }

    private func focusChip(_ title: LocalizedStringKey, minutes: Int) -> some View {
        Button(title) {
            Task { await runAction { _ = try await app.client.heartbeatRPC("focus.pause", args: ["minutes": .number(Double(minutes))]) } }
        }
        .font(.footnote)
        .disabled(busy)
    }

    private func rulePill(_ title: LocalizedStringKey, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                    .font(.caption)
                Text(title)
                    .font(.footnote.weight(.medium))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(active ? Color.green : .secondary)
            .background(
                (active ? Color.green.opacity(0.14) : Color.secondary.opacity(0.10)),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    private var botBindingsSection: some View {
        let bots = app.botTeam.bots.filter { !$0.hidden }
        let model = app.heartbeatBindings
        return Section {
            if !model.readable {
                Text("本机绑定设置无法读取，已暂停自动修改并保留旧设置。")
            } else if model.saving {
                ProgressView("正在核对引擎绑定…")
            } else if model.pending {
                Text("开关显示的是本机选择。引擎尚未确认，之前的观察或主动消息可能仍在继续。")
                    .font(.footnote)
                Button("重新核对绑定") {
                    model.synchronize(app.botTeam.bots, engine: app.client, retry: true)
                }
            }
            if bots.isEmpty {
                Text("暂无可绑定的 Bot。").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(bots) { bot in
                    let rule = model.rules[bot.id]
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(bot.name, isOn: Binding(
                            get: { model.rules[bot.id] != nil },
                            set: { on in
                                let next = on ? HeartbeatBotBindings.BotRule(deliver: true, observe: true) : nil
                                Task { await setBotRule(next, for: bot.id) }
                            }
                        ))
                        if let rule {
                            HStack(spacing: 10) {
                                rulePill("主动开口", active: rule.deliver) {
                                    Task {
                                        guard var copy = model.rules[bot.id] else { return }
                                        copy.deliver.toggle()
                                        await setBotRule(copy, for: bot.id)
                                    }
                                }
                                rulePill("观察画像", active: rule.observe) {
                                    Task {
                                        guard var copy = model.rules[bot.id] else { return }
                                        copy.observe.toggle()
                                        await setBotRule(copy, for: bot.id)
                                    }
                                }
                            }
                            .padding(.top, 2)
                        } else if !model.saving, let sessions = model.engineSessions,
                                  !sessions.isDisjoint(with: bot.chatSessions) {
                            // v1 sometimes dropped the local rule without removing the binding.
                            Button("移除引擎中仍存在的绑定") { Task { await setBotRule(nil, for: bot.id) } }
                                .buttonStyle(.borderless)
                        }
                    }
                    .disabled(!model.readable)
                    .padding(.vertical, 4)
                }
            }
            if let sessions = model.engineSessions, !sessions.isEmpty {
                LabeledContent("上次读取到的引擎绑定会话数", value: "\(sessions.count)")
            }
        } header: {
            Text("陪伴绑定（自动跟随 Bot 换段）")
        } footer: {
            Text("绑定 Bot 后，Bot 换新分段时心跳会自动迁移到最新会话；「主动开口」让它找你聊，「观察画像」让它默默了解你的兴趣。")
        }
        .groupedRow()
    }

    private var browseAndBiliSection: some View {
        Section("素材来源与兴趣") {
            NavigationLink { HeartbeatSeedsPage() } label: {
                Label("素材池管理", systemImage: "sparkles.rectangle.stack")
            }
            NavigationLink { HeartbeatInterestsPage() } label: {
                Label("兴趣方向与逛网时段", systemImage: "safari")
            }
            let loggedIn = bili?["loggedIn"].bool == true
            Button { showingBiliQR = true } label: {
                LabeledContent {
                    Text(loggedIn ? "已登录" : "未登录")
                        .foregroundStyle(loggedIn ? Color.green : .secondary)
                } label: {
                    Label("B 站观看历史同步", systemImage: "play.tv")
                        .foregroundStyle(.primary)
                }
            }
        }
        .groupedRow()
    }

    private var memoryAndBooksSection: some View {
        Section("画像、周报与小本本") {
            NavigationLink { HeartbeatProfilePage() } label: {
                Label("四分区用户画像", systemImage: "person.text.rectangle")
            }
            NavigationLink { HeartbeatWeeklyPage() } label: {
                Label("每周周报", systemImage: "calendar")
            }
            NavigationLink { HeartbeatBookPage(book: "ledger", title: "账本") } label: {
                Label("账本（待办约定）", systemImage: "checklist")
            }
            NavigationLink { HeartbeatBookPage(book: "corrections", title: "错题本") } label: {
                Label("错题本（避坑提醒）", systemImage: "exclamationmark.bubble")
            }
            NavigationLink { HeartbeatBookPage(book: "excerpts", title: "摘抄本") } label: {
                Label("摘抄本（金句收藏）", systemImage: "quote.opening")
            }
        }
        .groupedRow()
    }

    private var rhythmSection: some View {
        Section {
            Stepper(value: $intervalMin, in: 15...240, step: 5) {
                LabeledContent("心跳间隔", value: "\(intervalMin) 分钟")
            }
            Stepper(value: $maxDailySend, in: 1...30) {
                LabeledContent("每日主动上限", value: "\(maxDailySend) 次")
            }
            Stepper(value: $timeInjectMin, in: 0...180, step: 5) {
                LabeledContent("时间感知间隔", value: timeInjectMin == 0 ? "关闭" : "\(timeInjectMin) 分钟")
            }
            LabeledContent("安静时段开始") {
                TextField("01:00", text: $quietStart).multilineTextAlignment(.trailing).frame(width: 80)
            }
            LabeledContent("安静时段结束") {
                TextField("08:00", text: $quietEnd).multilineTextAlignment(.trailing).frame(width: 80)
            }
            Toggle("沉默时自动收束（不显示“本轮沉默”）", isOn: $concludeSilentTurn)
            Toggle("双轨状态栏", isOn: $statusbar)
            Toggle("无素材时允许按画像闲聊", isOn: $idleMode)
            Toggle("启用心理/情绪分区画像", isOn: $psyEnabled)
            Button("保存节律设置") { Task { await saveConfig() } }.disabled(busy)
        } header: {
            Text("节律与安静时段")
        } footer: {
            Text("配合「设置 → 后台运行 → 静音音频」，App 切后台时心跳也会按时运转；模型真开口时会发系统通知，沉默则零打扰。")
        }
        .groupedRow()
    }

    private func load() async {
        busy = true
        defer { busy = false; loading = false }
        error = nil
        do {
            async let s = app.client.heartbeatRPC("status")
            async let c = app.client.heartbeatRPC("config.get")
            async let b: Void = app.heartbeatBindings.inspect(engine: app.client)
            async let f = app.client.heartbeatRPC("focus.status")
            async let bl = app.client.heartbeatRPC("bili.status")
            await app.botTeam.refreshState()
            let (sv, cv, _, fv, blv) = try await (s, c, b, f, bl)
            status = sv
            config = cv
            focus = fv
            bili = blv
            syncFormFromConfig(cv)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func syncFormFromConfig(_ cv: JSON) {
        let ui = cv["ui"].isNull ? cv : cv["ui"]
        let pol = cv["policy"]
        intervalMin = ui["intervalMin"].int ?? pol["heartbeat"]["intervalMin"].int ?? 60
        maxDailySend = ui["maxDailySend"].int ?? pol["gate"]["maxDailySend"].int ?? 10
        quietStart = pol["gate"]["quietHours"]["start"].string ?? cv["quietStart"].string ?? "01:00"
        quietEnd = pol["gate"]["quietHours"]["end"].string ?? cv["quietEnd"].string ?? "08:00"
        timeInjectMin = ui["timeInjectMin"].int ?? cv["timeInjectMin"].int ?? 25
        concludeSilentTurn = ui["concludeSilentTurn"].bool ?? true
        statusbar = ui["statusbar"].bool ?? false
        idleMode = ui["idleMode"].bool ?? pol["heartbeat"]["idleMode"].bool ?? false
        psyEnabled = pol["profile"]["psyEnabled"].bool ?? false
    }

    private func saveConfig() async {
        await runAction {
            _ = try await app.client.heartbeatRPC("config.set", args: [
                "intervalMin": .number(Double(intervalMin)),
                "maxDailySend": .number(Double(maxDailySend)),
                "quietStart": .string(quietStart.trimmingCharacters(in: .whitespaces)),
                "quietEnd": .string(quietEnd.trimmingCharacters(in: .whitespaces)),
                "timeInjectMin": .number(Double(timeInjectMin)),
                "concludeSilentTurn": .bool(concludeSilentTurn),
                "statusbar": .bool(statusbar),
                "idleMode": .bool(idleMode),
                "psyEnabled": .bool(psyEnabled),
            ])
            app.showToast("心跳设置已保存")
        }
    }

    private func setBotRule(_ rule: HeartbeatBotBindings.BotRule?, for botId: String) async {
        do {
            try await app.heartbeatBindings.setRule(rule, for: botId, bots: app.botTeam.bots, engine: app.client)
        } catch is CancellationError {
            // A newer switch or engine generation owns the outcome.
        } catch {
            app.showToast("心跳绑定尚未确认，请检查引擎状态。", tone: .warning)
        }
    }

    private func runAction(_ op: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await op()
            await load()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func shortTimestamp(_ raw: String) -> String {
        String(raw.replacingOccurrences(of: "T", with: " ").prefix(16))
    }
}

private struct HeartbeatSeedsPage: View {
    @Environment(AppModel.self) private var app
    @State private var seeds: [JSON] = []
    @State private var loading = true

    var body: some View {
        List {
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if seeds.isEmpty {
                Text("素材池暂时为空，等心跳逛网或同步 B 站后会自动积累。").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(Array(seeds.enumerated()), id: \.offset) { _, seed in
                    let id = seed["id"].string ?? ""
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(seed["topic"].string ?? seed["source"].string ?? "素材").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if let used = seed["usedCount"].int {
                                Text("已用 \(used) 次").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Text(seed["summary"].string ?? seed["text"].string ?? seed["title"].string ?? "").font(.subheadline)
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) { Task { await mutate("seeds.delete", id: id) } }
                        Button("归档") { Task { await mutate("seeds.archive", id: id) } }
                    }
                }
            }
        }
        .groupedList()
        .navigationTitle("素材池")
        .task { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        if let res = try? await app.client.heartbeatRPC("seeds.list") {
            seeds = res["active"].array.isEmpty ? res["seeds"].array : res["active"].array
        }
    }

    private func mutate(_ endpoint: String, id: String) async {
        guard !id.isEmpty else { return }
        _ = try? await app.client.heartbeatRPC(endpoint, args: ["id": .string(id)])
        await reload()
    }
}

private struct HeartbeatInterestsPage: View {
    @Environment(AppModel.self) private var app
    @State private var topics: [String] = []
    @State private var draft = ""
    @State private var loading = true

    var body: some View {
        List {
            Section("添加兴趣方向") {
                HStack {
                    TextField("例如：独立游戏、AI 论文、咖啡…", text: $draft)
                    Button("添加") { Task { await add() } }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .groupedRow()

            Section("当前兴趣列表") {
                if loading {
                    ProgressView().frame(maxWidth: .infinity)
                } else if topics.isEmpty {
                    Text("使用默认兴趣方向。").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(topics, id: \.self) { item in
                        Text(item)
                            .swipeActions {
                                Button("移除", role: .destructive) { Task { await remove(item) } }
                            }
                    }
                }
            }
            .groupedRow()
        }
        .groupedList()
        .navigationTitle("兴趣方向")
        .task { await reload() }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        if let res = try? await app.client.heartbeatRPC("interests.list") {
            let list = res["interests"].array.compactMap { $0.string ?? $0["topic"].string ?? $0["name"].string }
            topics = list
        }
    }

    private func add() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        _ = try? await app.client.heartbeatRPC("interests.add", args: ["text": .string(text)])
        await reload()
    }

    private func remove(_ text: String) async {
        _ = try? await app.client.heartbeatRPC("interests.remove", args: ["text": .string(text)])
        await reload()
    }
}

private struct HeartbeatProfilePage: View {
    @Environment(AppModel.self) private var app
    @State private var digest = ""
    @State private var loading = true

    var body: some View {
        ScrollView {
            if loading {
                ProgressView().padding(.top, 40)
            } else if digest.isEmpty {
                ContentUnavailableView("画像还在积累中", systemImage: "person.text.rectangle", description: Text("多聊一阵后，心跳会自动整理四分区画像。"))
            } else {
                Text(verbatim: digest)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        }
        .navigationTitle("四分区用户画像")
        .task {
            defer { loading = false }
            if let res = try? await app.client.heartbeatRPC("profile.digest") {
                digest = res["digest"].string ?? res["text"].string ?? ""
            }
        }
    }
}

private struct HeartbeatWeeklyPage: View {
    @Environment(AppModel.self) private var app
    @State private var reports: [JSON] = []
    @State private var selectedText: String?
    @State private var selectedTitle = ""
    @State private var loading = true

    var body: some View {
        List {
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if reports.isEmpty {
                Text("还没有生成过周报。").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(Array(reports.enumerated()), id: \.offset) { _, item in
                    let id = item["id"].string ?? item["date"].string ?? item["name"].string ?? ""
                    Button(id.isEmpty ? "周报" : id) { Task { await open(id) } }
                }
            }
        }
        .groupedList()
        .navigationTitle("每周周报")
        .task {
            defer { loading = false }
            if let res = try? await app.client.heartbeatRPC("weekly.list") {
                reports = res["reports"].array.isEmpty ? res.array : res["reports"].array
            }
        }
        .sheet(isPresented: Binding(get: { selectedText != nil }, set: { if !$0 { selectedText = nil } })) {
            NavigationStack {
                ScrollView {
                    Text(verbatim: selectedText ?? "").textSelection(.enabled).padding().frame(maxWidth: .infinity, alignment: .leading)
                }
                .navigationTitle(selectedTitle)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { selectedText = nil } } }
            }
        }
    }

    private func open(_ id: String) async {
        selectedTitle = id
        if let res = try? await app.client.heartbeatRPC("weekly.get", args: ["id": .string(id)]) {
            selectedText = res["markdown"].string ?? res["summary"].string ?? res["text"].string ?? "\(res)"
        }
    }
}

private struct HeartbeatBookPage: View {
    @Environment(AppModel.self) private var app
    let book: String
    let title: String
    @State private var content = ""
    @State private var exists = false
    @State private var loading = true

    var body: some View {
        ScrollView {
            if loading {
                ProgressView().padding(.top, 40)
            } else if !exists || content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView("还没有内容", systemImage: "doc.text", description: Text("聊天时 Bot 会通过心跳工具自动帮你记入「\(title)」。"))
            } else {
                Text(verbatim: content)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        }
        .navigationTitle(title)
        .task {
            defer { loading = false }
            if let res: JSON = try? await LearningClient(engine: app.client).call("companion.heartbeatBook", ["name": .string(book)]) {
                exists = res["exists"].bool == true
                content = res["content"].string ?? ""
            }
        }
    }
}

private struct HeartbeatBiliQRSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var qrImage: UIImage?
    @State private var sessionId: String?
    @State private var statusText = "正在生成 B 站登录二维码…"

    var body: some View {
        VStack(spacing: 18) {
            if let qrImage {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 220, height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                ProgressView().frame(width: 220, height: 220)
            }
            Text(statusText).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Text("请用手机 B 站 App 扫描（或截图后在 B 站相册扫码）").font(.footnote).foregroundStyle(.tertiary)
        }
        .padding()
        .navigationTitle("B 站观看历史登录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        .task { await startAndPoll() }
    }

    private func startAndPoll() async {
        do {
            let res = try await app.client.heartbeatRPC("bili.login.start")
            sessionId = res["sessionId"].string
            if let dataUrl = res["qrDataUrl"].string ?? res["dataUrl"].string,
               let comma = dataUrl.firstIndex(of: ","),
               let bytes = Data(base64Encoded: String(dataUrl[dataUrl.index(after: comma)...])),
               let img = UIImage(data: bytes) {
                qrImage = img
                statusText = "等待扫码确认…"
            }
            guard let sid = sessionId else { return }
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(2.5))
                let poll = try await app.client.heartbeatRPC("bili.login.poll", args: ["sessionId": .string(sid)])
                let st = poll["status"].string ?? ""
                if st == "confirmed" || st == "ok" || poll["loggedIn"].bool == true {
                    statusText = "登录成功！"
                    app.showToast("B 站观看历史同步已开启")
                    try? await Task.sleep(for: .milliseconds(600))
                    dismiss()
                    return
                } else if st == "expired" {
                    statusText = "二维码已过期，请关闭重试"
                    return
                } else if st == "scanned" {
                    statusText = "已扫码，请在 B 站 App 点击确认"
                }
            }
        } catch is CancellationError {
        } catch {
            statusText = error.localizedDescription
        }
    }
}
