import SwiftUI
import WebKit

/// Native SwiftUI Observatory for upstream `@ssamurias/dsh-fish` (`/dsh-fish/*`).
/// Strictly preserves upstream's philosophy: observe growth and configure environment only —
/// zero persona sliders, zero favorability gauges, zero direct personality edits.
struct ChatFishSettings: View {
    @Environment(AppModel.self) private var app
    @State private var stateData: JSON?
    @State private var config: JSON?
    @State private var bili: JSON?
    @State private var homeSessionId: String?
    @State private var loading = true
    @State private var busy = false
    @State private var error: String?
    @State private var webSheet: WebTarget?
    @State private var showingBiliQR = false
    @State private var showingBotSettings = false

    // Editable environment settings (`/dsh-fish/config`)
    @State private var wakesPerDay = 1
    @State private var windowStart = "20:00"
    @State private var windowEnd = "23:00"
    @State private var proactiveEnabled = false
    @State private var proactiveMaxPerDay = 2
    @State private var proactiveAllowDoing = false
    @State private var diaryVisible = false
    @State private var browseEnabled = true
    @State private var videoEnabled = true
    @State private var allowMemeTool = true

    struct WebTarget: Identifiable {
        let id = UUID()
        let title: String
        let url: URL
    }

    var body: some View {
        List {
            if let error {
                Section {
                    Text(verbatim: error).foregroundStyle(Palette.removed)
                    Button("重试") { Task { await load() } }
                }
                .groupedRow()
            } else if loading {
                Section { ProgressView().frame(maxWidth: .infinity) }.groupedRow()
            } else {
                homeAndObservatorySection
                growthSection
                bilibiliSection
                environmentSection
            }
        }
        .groupedList()
        .scrollDismissesKeyboard(.interactively)
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $webSheet) { target in
            NavigationStack {
                FishWebView(url: target.url)
                    .navigationTitle(target.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("完成") { webSheet = nil } }
                    }
            }
        }
        .sheet(isPresented: $showingBiliQR, onDismiss: { Task { await load() } }) {
            NavigationStack { FishBiliQRSheet() }
        }
        .sheet(isPresented: $showingBotSettings) {
            if let bot = boundBot {
                BotDetailView(botId: bot.id)
            }
        }
    }

    private var visibleBots: [BotInfo] {
        app.botTeam.bots.filter { !$0.hidden }
    }

    private var boundBot: BotInfo? {
        guard let id = app.fishBindings.boundBotId else { return nil }
        return app.botTeam.bot(id)
    }

    private var homeAndObservatorySection: some View {
        Section {
            Picker("绑定的 Bot", selection: Binding(
                get: { app.fishBindings.boundBotId ?? "" },
                set: { next in
                    let target = next.isEmpty ? nil : next
                    guard target != app.fishBindings.boundBotId else { return }
                    Task { await bindBot(target) }
                }
            )) {
                Text("未绑定").tag("")
                ForEach(visibleBots) { bot in
                    Text(verbatim: bot.name).tag(bot.id)
                }
                if let boundId = app.fishBindings.boundBotId,
                   !visibleBots.contains(where: { $0.id == boundId }) {
                    Text(verbatim: boundBot?.name ?? boundId).tag(boundId)
                }
            }
            .disabled(busy)

            switch app.fishBindings.state {
            case .saving:
                ProgressView("正在同步 Bot 绑定")
            case .pending:
                Text("等待 Bot 或大肥鱼插件就绪").foregroundStyle(.secondary)
            case .degraded:
                Text("绑定已保存，插件尚未生效").foregroundStyle(.orange)
            case .failed:
                Text("绑定同步失败，请重试").foregroundStyle(.orange)
            case .idle, .active:
                EmptyView()
            }
            if let bot = boundBot {
                Button {
                    LinkInbox.shared.request = LinkRequest(link: .bot(bot.id))
                } label: {
                    Label("打开「\(bot.name)」私聊", systemImage: "bubble.left.and.bubble.right.fill")
                        .fontWeight(.medium)
                }
                Button { showingBotSettings = true } label: {
                    Label("Bot 工具权限", systemImage: "lock.shield")
                }
            } else {
                Text("请先在上方选择一个 Bot，大肥鱼的自主生长会直接绑定到该 Bot。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Button { Task { await openMemoryMap() } } label: {
                Label("打开交互式记忆星图", systemImage: "sparkles")
            }
            Button { Task { await openWiki() } } label: {
                Label("查看内置说明百科", systemImage: "book.pages")
            }
        } header: {
            Text("绑定 Bot")
        } footer: {
            Text("大肥鱼只绑定到你选择的 Bot，自动跟随该 Bot 换段与改名；她的成长记忆、定时醒来和「劲儿」主动发言都会直接落在这个 Bot 私聊里，不再单独开房间。")
        }
        .groupedRow()
    }

    private var growthSection: some View {
        let day = stateData?["day"].int ?? stateData?["growthDays"].int ?? 1
        let stage = stateData?["stageName"].string ?? stateData?["stage"].string ?? "成长中"
        let beliefs = stateData?["beliefCount"].int ?? 0
        let eventsTotal = stateData?["counts"]["total"].int ?? 0
        return Section("成长观测") {
            LabeledContent("相处天数", value: "第 \(day) 天")
            LabeledContent("当前阶段", value: stage)
            LabeledContent("成长记录", value: "\(eventsTotal) 条事件 · \(beliefs) 条信念")
            NavigationLink { FishDetailListPage(kind: .beliefs) } label: {
                Label("她的信念与立场", systemImage: "lightbulb")
            }
            NavigationLink { FishDetailListPage(kind: .rules) } label: {
                Label("她自己立下的规则", systemImage: "list.bullet.rectangle")
            }
            NavigationLink { FishDetailListPage(kind: .diary) } label: {
                Label("她的日记", systemImage: "book.closed")
            }
            NavigationLink { FishDetailListPage(kind: .works) } label: {
                Label("作品集与梦境", systemImage: "paintpalette")
            }
        }
        .groupedRow()
    }

    private var bilibiliSection: some View {
        let loggedIn = bili?["ok"].bool == true && bili?["state"].string == "ok"
        let nick = bili?["name"].string ?? bili?["nick"].string ?? ""
        let note = bili?["note"].string ?? ""
        return Section {
            Button { showingBiliQR = true } label: {
                LabeledContent {
                    Text(loggedIn ? (nick.isEmpty ? "已登录" : nick) : "未登录")
                        .foregroundStyle(loggedIn ? Color.green : .secondary)
                } label: {
                    Label("B 站扫码登录（她自己刷 B 站）", systemImage: "play.rectangle")
                        .foregroundStyle(.primary)
                }
            }
            if !loggedIn && !note.isEmpty {
                Text(verbatim: note).font(.caption).foregroundStyle(.secondary)
            }
            Toggle("允许她日常逛 B 站", isOn: $browseEnabled)
            Toggle("允许抽帧看 B 站视频画面（内置 FFmpeg）", isOn: $videoEnabled)
        } header: {
            Text("上网与 B 站")
        } footer: {
            Text("Firefly 内置了 FFmpeg，支持她用原版 9 帧拼图看 B 站视频画面和字幕。")
        }
        .groupedRow()
    }

    private var environmentSection: some View {
        Section {
            Stepper(value: $wakesPerDay, in: 0...12) {
                LabeledContent("每日定时醒来次数", value: "\(wakesPerDay) 次")
            }
            LabeledContent("醒来窗口开始") {
                TextField("20:00", text: $windowStart).multilineTextAlignment(.trailing).frame(width: 80)
            }
            LabeledContent("醒来窗口结束") {
                TextField("23:00", text: $windowEnd).multilineTextAlignment(.trailing).frame(width: 80)
            }
            Toggle("开启「劲儿」主动找你说话", isOn: $proactiveEnabled)
            if proactiveEnabled {
                Stepper(value: $proactiveMaxPerDay, in: 1...12) {
                    LabeledContent("每日主动说话上限", value: "\(proactiveMaxPerDay) 次")
                }
                Toggle("允许主动「动手回合」", isOn: $proactiveAllowDoing)
            }
            Toggle("允许查看她的日记", isOn: $diaryVisible)
            Toggle("放行梗百科查询工具（听懂热梗）", isOn: $allowMemeTool)
            Button("保存环境设置") { Task { await saveConfig() } }.disabled(busy)
        } header: {
            Text("生长环境配置")
        } footer: {
            Text("只调节时间窗口与活动环境，不干涉她的性格。")
        }
        .groupedRow()
    }

    private func load() async {
        busy = true
        defer { busy = false; loading = false }
        error = nil
        do {
            async let st = app.client.fishRequest("state")
            async let cfg = app.client.fishRequest("config")
            async let hm = app.client.fishRequest("home")
            async let botList: Void = app.botTeam.refreshState()
            let (stv, cfgv, hmv) = try await (st, cfg, hm)
            await botList
            app.fishBindings.synchronize(app.botTeam.bots, engine: app.client, companionMeta: app.heartbeatBindings)
            let blv = try? await app.client.fishRequest("bili/state")
            stateData = stv
            config = cfgv["config"].isNull ? cfgv : cfgv["config"]
            bili = blv
            homeSessionId = hmv["session"]["id"].string
                ?? stv["home"]["sessionId"].string
                ?? hmv["sessionId"].string
            if let c = config { applyConfig(c) }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func bindBot(_ botId: String?) async {
        busy = true
        defer { busy = false }
        do {
            try await app.fishBindings.setBoundBot(
                botId,
                bots: app.botTeam.bots,
                engine: app.client,
                companionMeta: app.heartbeatBindings
            )
            if app.fishBindings.state != .active {
                app.showToast("绑定已保存，插件尚未生效", tone: .warning)
            } else if let botId, let bot = app.botTeam.bot(botId) {
                app.showToast("已将大肥鱼绑定到「\(bot.name)」", tone: .success)
            } else {
                app.showToast("已解除大肥鱼 Bot 绑定")
            }
            await load()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func applyConfig(_ c: JSON) {
        wakesPerDay = c["wakesPerDay"].int ?? 1
        let firstWindow = c["windows"].array.first?.array ?? c["window"].array
        if firstWindow.count >= 2 {
            windowStart = firstWindow[0].string ?? "20:00"
            windowEnd = firstWindow[1].string ?? "23:00"
        }
        proactiveEnabled = c["proactive"]["enabled"].bool ?? false
        proactiveMaxPerDay = c["proactive"]["maxPerDay"].int ?? 2
        proactiveAllowDoing = c["proactive"]["allowDoing"].bool ?? false
        diaryVisible = c["diary"]["visible"].bool ?? false
        browseEnabled = c["browse"]["enabled"].bool ?? true
        videoEnabled = c["video"]["enabled"].bool ?? true
        let allow = c["tools"]["allow"].array.compactMap(\.string)
        allowMemeTool = allow.contains("search_meme_wiki")
    }

    private func saveConfig() async {
        busy = true
        defer { busy = false }
        do {
            var allow = config?["tools"]["allow"].array.compactMap(\.string) ?? []
            if allowMemeTool && !allow.contains("search_meme_wiki") {
                allow.append("search_meme_wiki")
            } else if !allowMemeTool {
                allow.removeAll { $0 == "search_meme_wiki" }
            }
            var patch: [String: JSON] = [
                "wakesPerDay": .number(Double(wakesPerDay)),
                "windows": .array([.array([.string(windowStart), .string(windowEnd)])]),
                "proactive": [
                    "enabled": .bool(proactiveEnabled),
                    "maxPerDay": .number(Double(proactiveMaxPerDay)),
                    "allowDoing": .bool(proactiveAllowDoing),
                ],
                "diary": ["visible": .bool(diaryVisible)],
                "browse": ["enabled": .bool(browseEnabled)],
                "video": ["enabled": .bool(videoEnabled)],
                "tools": ["allow": .array(allow.map(JSON.string))],
            ]
            if !allowMemeTool { patch["allowShrink"] = .string("confirm") }
            _ = try await app.client.fishRequest("config", method: "POST", body: .object(patch), requireOK: true)
            app.showToast("大肥鱼环境设置已保存")
            await load()
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func openMemoryMap() async {
        do {
            let res = try await app.client.fishRequest("memory-map")
            if let raw = res["url"].string, let url = URL(string: raw) {
                webSheet = WebTarget(title: "记忆星图", url: url)
            } else {
                app.showToast("记忆星图服务尚未就绪", tone: .warning)
            }
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func openWiki() async {
        let fallback = app.client.origin.appendingPathComponent("dsh-fish/wiki")
        webSheet = WebTarget(title: "大肥鱼内置百科", url: fallback)
    }
}

private struct FishDetailListPage: View {
    enum Kind { case beliefs, rules, diary, works }
    @Environment(AppModel.self) private var app
    let kind: Kind
    @State private var items: [String] = []
    @State private var noteText: String?
    @State private var loading = true
    @State private var growthRows: [JSON] = []
    @State private var reviewBusy = false
    @State private var pendingReview: JSON?
    @State private var reviewError: String?

    private var title: String {
        switch kind {
        case .beliefs: "信念与立场"
        case .rules: "自定规则"
        case .diary: "她的日记"
        case .works: "作品与梦境"
        }
    }

    var body: some View {
        List {
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if items.isEmpty {
                Text(verbatim: noteText ?? "还没有记录，继续和她自然相处就会慢慢长出来。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(items.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line).font(.subheadline).textSelection(.enabled)
                }
            }
            if kind == .beliefs && !growthRows.isEmpty {
                Section("近期成长记录") {
                    ForEach(Array(growthRows.enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: row["text"].string ?? "")
                            if let date = row["at"].string {
                                Text(verbatim: date).font(.caption).foregroundStyle(.secondary)
                            }
                            let basis = row["basis"].array.compactMap { growthBasisLabel($0.string) }
                            if !basis.isEmpty {
                                Text(verbatim: basis.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            }
                            if !row["withdrawals"].array.isEmpty {
                                Button("恢复成长记录") { pendingReview = row }.disabled(reviewBusy)
                            } else if row["canWithdraw"].bool == true {
                                Button("撤销成长记录", role: .destructive) { pendingReview = row }.disabled(reviewBusy)
                            } else {
                                Text("后续修订引用了这条记录。").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if let reviewError {
                Text(verbatim: reviewError).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .groupedList()
        .navigationTitle(title)
        .task { await load() }
        .confirmationDialog("更改成长记录", isPresented: Binding(
            get: { pendingReview != nil }, set: { if !$0 { pendingReview = nil } }
        )) {
            if let row = pendingReview {
                if row["withdrawals"].array.isEmpty {
                    Button("撤销成长记录", role: .destructive) { Task { await review(row, restoring: false) } }
                } else {
                    Button("恢复成长记录") { Task { await review(row, restoring: true) } }
                }
            }
        } message: {
            Text("原始记录会保留。撤销后，这条记录不再参与推导信念。")
        }
    }

    private func growthBasisLabel(_ basis: String?) -> String? {
        switch basis {
        case "told": String(localized: "亲耳听到")
        case "relayed": String(localized: "他人转述")
        case "work": String(localized: "书籍或作品")
        case "crowd": String(localized: "公开留言或群聊")
        default: nil
        }
    }

    private func review(_ row: JSON, restoring: Bool) async {
        guard !reviewBusy, let id = row["id"].string else { return }
        reviewBusy = true
        reviewError = nil
        defer { reviewBusy = false }
        var body: [String: JSON] = ["id": .string(id), "action": .string(restoring ? "restore" : "withdraw")]
        if restoring, let marker = row["withdrawals"].array.first?.string { body["withdrawal"] = .string(marker) }
        do {
            let result = try await app.client.fishRequest("firefly-growth-review", body: .object(body), requireOK: true)
            if result["identityRefreshed"].bool == false {
                reviewError = String(localized: "已保存，但未能刷新人格资料。")
            }
        } catch {
            reviewError = error.localizedDescription
        }
        await load()
    }

    private func load() async {
        defer { loading = false }
        do {
            switch kind {
            case .beliefs:
                let res = try await app.client.fishRequest("beliefs")
                growthRows = (try? await app.client.fishRequest("firefly-growth-review"))?["rows"].array ?? []
                let active = res["active"].array.compactMap { $0["text"].string ?? $0.string }
                let refusals = res["refusals"].array.compactMap {
                    let t = $0["text"].string ?? $0.string ?? ""
                    return t.isEmpty ? nil : "[拒绝边界] \(t)"
                }
                items = active + refusals
            case .rules:
                let res = try await app.client.fishRequest("rules")
                var lines: [String] = []
                for (_, layer) in res["layers"].object {
                    for item in layer.array {
                        let t = item["title"].string ?? item["text"].string ?? item["id"].string ?? ""
                        let d = item["summary"].string ?? item["desc"].string ?? ""
                        if !t.isEmpty { lines.append(d.isEmpty ? t : "\(t)\n\(d)") }
                    }
                }
                if lines.isEmpty {
                    lines = res["history"].array.compactMap { $0["text"].string ?? $0["rule"].string }
                }
                items = lines
            case .diary:
                let res = try await app.client.fishRequest("diary")
                noteText = res["note"].string
                items = res["items"].array.compactMap {
                    let day = $0["date"].string ?? ""
                    let body = $0["text"].string ?? $0["content"].string ?? ""
                    return body.isEmpty ? nil : "\(day)\n\(body)"
                }
            case .works:
                let works = try? await app.client.fishRequest("works")
                let dreams = try? await app.client.fishRequest("dream")
                let w = (works?["items"].array ?? []).compactMap {
                    let t = $0["title"].string ?? $0["name"].string ?? ""
                    return t.isEmpty ? nil : "[作品] \(t)"
                }
                let d = (dreams?["items"].array ?? []).compactMap {
                    let t = $0["text"].string ?? ""
                    return t.isEmpty ? nil : "[梦境] \(t)"
                }
                items = w + d
            }
        } catch {
            items = []
        }
    }
}

private struct FishBiliQRSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var qrSVG: String?
    @State private var qrKey: String?
    @State private var confirmedName: String?
    @State private var saving = false
    @State private var statusText = "正在生成 B 站登录二维码…"

    var body: some View {
        VStack(spacing: 18) {
            if let qrSVG, !qrSVG.isEmpty {
                FishQRSVGView(svg: qrSVG)
                    .frame(width: 220, height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                ProgressView().frame(width: 220, height: 220)
            }
            Text(statusText).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let confirmedName {
                Button {
                    Task { await saveConfirmed() }
                } label: {
                    Text(saving ? "正在保存…" : "确认保存「\(confirmedName)」的 B 站登录")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(saving)
            }
            Text("用手机 B 站扫码后，她就可以自己刷首页、看字幕和看视频画面。")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .navigationTitle("大肥鱼 B 站登录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
        }
        .task { await startAndPoll() }
        .onDisappear {
            if let key = qrKey, confirmedName == nil {
                Task { _ = try? await app.client.fishRequest("bili/qr/drop", method: "POST", body: ["key": .string(key)]) }
            }
        }
    }

    private func startAndPoll() async {
        do {
            let res = try await app.client.fishRequest("bili/qr", method: "POST", body: [:], requireOK: true)
            qrSVG = res["svg"].string
            qrKey = res["key"].string
            guard let key = qrKey, !key.isEmpty else {
                statusText = res["why"].string ?? "未能获取二维码"
                return
            }
            statusText = "等待 B 站扫码确认…"
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(2))
                let poll = try await app.client.fishRequest("bili/qr/status", query: [URLQueryItem(name: "key", value: key)])
                let st = poll["state"].string ?? ""
                if st == "confirmed" {
                    let name = poll["account"]["name"].string ?? "B 站账号"
                    confirmedName = name
                    statusText = "已扫码确认（\(name)），点下方按钮保存登录。"
                    return
                } else if st == "saved" {
                    statusText = "登录已保存！"
                    app.showToast("大肥鱼 B 站已登录")
                    try? await Task.sleep(for: .milliseconds(500))
                    dismiss()
                    return
                } else if st == "expired" || st == "gone" || st == "error" {
                    statusText = poll["why"].string ?? "二维码已过期，请关闭后重新打开"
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

    private func saveConfirmed() async {
        guard let key = qrKey, !saving else { return }
        saving = true
        defer { saving = false }
        do {
            _ = try await app.client.fishRequest("bili/qr/save", method: "POST", body: ["key": .string(key)], requireOK: true)
            app.showToast("大肥鱼 B 站登录已保存")
            dismiss()
        } catch {
            statusText = error.localizedDescription
        }
    }
}

private struct FishQRSVGView: UIViewRepresentable {
    let svg: String

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero)
        view.isOpaque = false
        view.backgroundColor = .white
        view.scrollView.isScrollEnabled = false
        let html = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>html,body{margin:0;padding:0;width:100%;height:100%;display:flex;align-items:center;justify-content:center;background:#fff}svg{width:100%;height:100%}</style>
        </head><body>\(svg)</body></html>
        """
        view.loadHTMLString(html, baseURL: nil)
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct FishWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
