import SwiftUI

/// 待办: what the agents have under way on this phone.
///
/// Most of it needs the engine to keep running when the app is away (a background job, a
/// switched-on automation, a connected chat app, and running sessions, which the page only counts:
/// the conversation list and the Bot tab already show them). The page reads the same lists as
/// `BackgroundKeeper`, so its top row says exactly whether leaving the app keeps it running, and why.
/// Below them come the things that do not need it: the browsers with a page open, and the system
/// alarms the agent set (the Clock app does not show them).
struct TodoPage: View {
    /// The 待办 tab, under a large title; otherwise a sheet (`SheetStack`, an iPad before iOS 18).
    var asTab = false
    /// Opens a conversation, a Bot's chat or a group where the shell shows them.
    let open: (RunningWork.Place) -> Void

    @Environment(AppModel.self) private var app
    @AppStorage(BackgroundKeeper.enabledKey) private var keepAlive = true
    @State private var confirmingOff = false
    @State private var stopping: JobRow?
    @State private var output: JobRow?
    @State private var catalog = ScheduleCatalog()
    @State private var shownBrowser: BrowserModel?
    @State private var alarms = AppAlarms()
    @State private var removingAlarm: AppAlarm?

    var body: some View {
        let sessions = app.runningWork.count
        let jobs = app.liveJobs.sorted { $0.startedAt < $1.startedAt }
        let schedules = app.armedSchedules
        let chatApps = app.chatAppLinks
        let browsers = app.openBrowsers
        List {
            Section {
                status(sessions: sessions, holds: sessions > 0 || !jobs.isEmpty || !schedules.isEmpty || !chatApps.isEmpty)
                Toggle(isOn: Binding(get: { keepAlive }, set: { on in
                    if on { keepAlive = true } else { confirmingOff = true }
                })) {
                    Text("有后台任务时保持运行")
                }
            } footer: {
                Text([String(localized: "只算这台手机上要引擎才能进行的事。远程控制的会话在电脑上跑，不受影响。"),
                      app.chatAppsNote(keepingAlive: keepAlive)].compactMap { $0 }.joined(separator: "\n"))
            }

            if !jobs.isEmpty {
                Section("后台任务") {
                    // The clock ticks inside each row: wrapped around the ForEach, the list takes every job for one row and its swipe shows all their stop buttons.
                    ForEach(jobs) { job in jobRow(job) }
                }
            }

            if !schedules.isEmpty {
                Section {
                    ForEach(schedules, id: \.["id"]) { record in
                        NavigationLink {
                            ScheduleDetailView(catalog: catalog, taskId: record["id"].string ?? "", openSession: { open(.session($0)) }, delete: delete)
                        } label: {
                            ScheduleRow(record: record)
                        }
                    }
                    NavigationLink { SchedulesView(openSession: { open(.session($0)) }) } label: {
                        Text("全部自动化")
                    }
                } header: {
                    Text("开启的自动化")
                } footer: {
                    Text("到点时要 App 在运行才会执行。")
                }
            }

            if !chatApps.isEmpty {
                Section {
                    ForEach(chatApps) { link in
                        NavigationLink { BotIMPage() } label: { chatAppRow(link) }
                    }
                } header: {
                    Text("聊天软件")
                } footer: {
                    Text("这些聊天软件发来的消息，要 App 在运行才收得到。")
                }
            }

            if !browsers.isEmpty {
                Section {
                    ForEach(browsers, id: \.owner) { browser in browserRow(browser) }
                } header: {
                    Text("打开的浏览器")
                } footer: {
                    Text("离开 App 后网页会暂停，回来时接着用，不需要 App 一直运行。")
                }
            }

            if !alarms.alarms.isEmpty {
                Section {
                    ForEach(alarms.alarms) { alarm in alarmRow(alarm) }
                } header: {
                    Text("闹钟")
                } footer: {
                    Text("到点由系统响铃，不需要 App 在运行。这些闹钟在系统「时钟」App 里看不到。")
                }
            }
        }
        .navigationTitle(Self.title)
        .toolbarTitleDisplayMode(asTab ? .large : .inline)
        .navigationDestination(item: $output) { job in TodoJobOutput(sessionId: job.owner ?? "", job: job) }
        .onChange(of: keepAlive) { BackgroundKeeper.shared.settingsChanged() }
        .alert("关闭后台保持运行？", isPresented: $confirmingOff) {
            Button("取消", role: .cancel) {}
            Button("关闭", role: .destructive) { keepAlive = false }
        } message: {
            Text([String(localized: "离开 App 后，进行中的任务最多再跑约 30 秒，之后引擎可能被系统暂停，自动化和开发服务器会中断。"),
                  app.chatAppsOffWarning].compactMap { $0 }.joined(separator: "\n"))
        }
        .stopJobDialog($stopping) { job in Task { await stop(job) } }
        .confirmationDialog("删除这个闹钟？", isPresented: Binding(get: { removingAlarm != nil }, set: { if !$0 { removingAlarm = nil } }),
                            titleVisibility: .visible, presenting: removingAlarm) { alarm in
            Button("删除", role: .destructive) { remove(alarm) }
        } message: { alarm in
            Text(verbatim: "\(time(of: alarm)) \(alarm.title ?? String(localized: "闹钟"))")
        }
        // A sheet, as a link from the chat opens it: a look at the page, put away with the chevron.
        .sheet(isPresented: Binding(get: { shownBrowser != nil }, set: { if !$0 { shownBrowser = nil } })) {
            if let shownBrowser {
                FullScreenBrowser(model: shownBrowser) { self.shownBrowser = nil }
                    .presentationDragIndicator(.visible)
            }
        }
        // The detail pages read and edit through the catalog; the rows come from the app's own copy.
        .task(id: app.revision("schedule/changed")) { await catalog.load(app.client) }
        .task { await alarms.follow() }
    }

    /// The tab's name and the page's title.
    static var title: String {
        String(localized: "tab.todo", defaultValue: "待办", comment: "Tab and page title: what the agents have under way on this phone (running sessions, background jobs, automations)")
    }

    // MARK: Rows

    /// Whether leaving the app now keeps it running, and how many conversations are at work.
    private func status(sessions: Int, holds: Bool) -> some View {
        let (icon, title, detail): (String, String, String) =
            if !holds {
                ("moon.zzz", String(localized: "没有需要后台运行的事"), String(localized: "离开 App 后，系统会照常暂停它，回来时自动恢复。"))
            } else if keepAlive {
                ("bolt.horizontal.circle", String(localized: "离开 App 后会保持运行"), String(localized: "这些事需要引擎继续运行，会多耗一些电。"))
            } else {
                ("exclamationmark.triangle", String(localized: "后台保持运行已关闭"), String(localized: "离开 App 后，这些事可能被系统暂停。"))
            }
        return HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Palette.onInk)
                .frame(width: 38, height: 38)
                .background(holds && !keepAlive ? Palette.waiting : Palette.ink, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body).foregroundStyle(Palette.ink)
                if sessions > 0 {
                    HStack(spacing: 6) {
                        StatusDot(state: .running)
                        Text("\(sessions) 个会话进行中")
                    }
                    .font(.footnote).foregroundStyle(Palette.ink)
                }
                Text(detail).font(.footnote).foregroundStyle(Palette.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    /// A connected chat app, and the Bot its messages go to.
    private func chatAppRow(_ link: ChatAppLink) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(link.app).font(.subheadline).foregroundStyle(Palette.ink)
            if let bot = link.bot {
                Text("交给\(bot)").font(.caption).foregroundStyle(Palette.secondary).lineLimit(1)
            }
        }
    }

    /// The job (its output a tap away), and a way to the conversation or Bot it was started in, so
    /// what it is for is not forgotten. A subagent's job names the conversation the subagent works
    /// for, not the brief it was handed.
    private func jobRow(_ job: JobRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { if job.owner != nil { output = job } } label: {
                HStack(spacing: 8) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in JobRowLabel(job: job, now: context.date) }
                    Spacer(minLength: 8)
                    if job.owner != nil { chevron }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let owner = job.owner {
                placeLink(app.place(of: owner), title: app.title(of: app.rootSession(of: owner)))
            }
        }
        .swipeActions {
            if job.status == "running", job.owner != nil {
                Button { stopping = job } label: { Label("停止", systemImage: "stop.fill") }
                    .tint(Palette.removed)
            }
        }
        .contextMenu {
            Button { copyToPasteboard(job.label) } label: { Label("复制", systemImage: "doc.on.doc") }
            if job.status == "running", job.owner != nil {
                Button(role: .destructive) { stopping = job } label: { Label("停止", systemImage: "stop.fill") }
            }
        }
    }

    /// A browser with a page open: the page in front (a tap shows it), how many tabs, whether the
    /// agent is at work in it, and the way to its conversation or Bot.
    private func browserRow(_ browser: BrowserModel) -> some View {
        let place = app.place(ofBrowser: browser.owner)
        let front = browser.selected.flatMap { $0.started ? $0 : nil } ?? browser.tabs.first(where: \.started)
        let site = FullScreenBrowser.site(front?.url.flatMap(URL.init(string:)))
        let pages = browser.tabs.filter(\.started).count
        let detail = [site,
                      pages > 1 ? String(localized: "\(pages) 个标签页") : nil,
                      browser.agentBusy ? String(localized: "智能体正在用") : nil].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 6) {
            Button { shownBrowser = browser } label: {
                HStack(spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Group {
                            if browser.agentBusy { StatusDot(state: .running) } else { Image(systemName: "globe").font(.caption).foregroundStyle(Palette.secondary) }
                        }
                        .frame(width: 14)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(front?.title.flatMap { $0.isEmpty ? nil : $0 } ?? site ?? String(localized: "浏览器"))
                                .font(.subheadline).foregroundStyle(Palette.ink).lineLimit(2)
                            if !detail.isEmpty {
                                Text(detail).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1)
                            }
                        }
                    }
                    Spacer(minLength: 8)
                    chevron
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            placeLink(place, title: app.title(of: place))
        }
    }

    /// A system alarm: when it rings, what for, and on which days. Swiping deletes it, as the Clock
    /// app cannot.
    private func alarmRow(_ alarm: AppAlarm) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(time(of: alarm))
                .font(.title3.monospacedDigit())
                .foregroundStyle(alarm.ringing ? Palette.waiting : Palette.ink)
            VStack(alignment: .leading, spacing: 2) {
                Text(alarm.title ?? String(localized: "闹钟")).font(.subheadline).foregroundStyle(Palette.ink).lineLimit(2)
                Text(alarm.ringing ? String(localized: "正在响") : repeats(of: alarm))
                    .font(.caption).foregroundStyle(alarm.ringing ? Palette.waiting : Palette.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .swipeActions {
            Button { removingAlarm = alarm } label: { Label("删除", systemImage: "trash") }
                .tint(Palette.removed)
        }
        .contextMenu {
            Button(role: .destructive) { removingAlarm = alarm } label: { Label("删除", systemImage: "trash") }
        }
    }

    /// The way from a row to the conversation, Bot or group it belongs to.
    private func placeLink(_ place: RunningWork.Place, title: String) -> some View {
        Button { open(place) } label: {
            HStack(spacing: 4) {
                switch place {
                case .session: Image("fp.message")
                case .bot: Image("fp.bot")
                case .room: Image(systemName: "person.2")
                }
                Text(title).lineLimit(1)
                Image(systemName: "chevron.forward").font(.caption2.weight(.semibold))
            }
            .font(.caption)
            .foregroundStyle(Palette.secondary)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 24)
        .accessibilityLabel(Text("前往\(title)"))
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
    }

    /// When an alarm rings: the time of day, or the date and time of one set to a fixed moment.
    private func time(of alarm: AppAlarm) -> String {
        if let hour = alarm.hour, let minute = alarm.minute,
           let date = Calendar.current.date(from: DateComponents(hour: hour, minute: minute)) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return alarm.date?.formatted(date: .abbreviated, time: .shortened) ?? ""
    }

    /// The days an alarm rings on.
    private func repeats(of alarm: AppAlarm) -> String {
        let days = Set(alarm.weekdays)
        switch days {
        case []: return String(localized: "只响一次")
        case [.monday, .tuesday, .wednesday, .thursday, .friday, .saturday, .sunday]: return String(localized: "每天")
        case [.monday, .tuesday, .wednesday, .thursday, .friday]: return String(localized: "工作日")
        case [.saturday, .sunday]: return String(localized: "周末")
        default:
            let symbols = Calendar.current.shortWeekdaySymbols
            let index: [Locale.Weekday: Int] = [.sunday: 0, .monday: 1, .tuesday: 2, .wednesday: 3, .thursday: 4, .friday: 5, .saturday: 6]
            return alarm.weekdays.compactMap { index[$0].map { symbols[$0] } }.formatted(.list(type: .and))
        }
    }

    // MARK: Actions

    private func stop(_ job: JobRow) async {
        guard let owner = job.owner else { return }
        do {
            try await app.client.call("job/kill", ["request": ["sessionId": .string(owner), "jobId": .string(job.id)]])
            Haptics.firm()
        } catch {
            Haptics.error()
            app.showToast(String(localized: "停止失败"), tone: .warning)
        }
    }

    private func remove(_ alarm: AppAlarm) {
        if alarms.cancel(alarm) {
            Haptics.firm()
        } else {
            Haptics.error()
            app.showToast(String(localized: "无法删除闹钟"), tone: .warning)
        }
    }

    /// As the automation page deletes: hard delete, the outcome in the shell toast.
    private func delete(_ record: JSON) async -> Bool {
        do {
            _ = try await app.client.call("schedule/edit", ["request": ["id": record["id"], "action": "delete"]])
            Haptics.success()
            app.showToast(String(localized: "任务已删除"))
            await catalog.load(app.client)
            return true
        } catch {
            Haptics.error()
            app.showToast(String(localized: "无法删除任务"))
            return false
        }
    }
}

/// A job's live output from the 待办 tab: the page the conversation's job list pushes, with
/// that session's roster followed for as long as it is open.
private struct TodoJobOutput: View {
    let sessionId: String
    let job: JobRow
    @Environment(AppModel.self) private var app
    @State private var jobs = JobsModel()

    var body: some View {
        JobOutputView(sessionId: sessionId, jobs: jobs, job: job)
            .task { await jobs.follow(sessionId: sessionId, app: app) }
    }
}
