import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum PetActivity: Int, CaseIterable {
    case resting, thinking, playing, coding, searching, celebrating, waitingForApproval, standby

    var workshopName: String {
        switch self {
        case .resting: "resting"
        case .standby: "standby"
        case .thinking: "thinking"
        case .playing: "playing"
        case .coding: "coding"
        case .searching: "searching"
        case .celebrating: "celebrating"
        case .waitingForApproval: "waiting"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .resting: "休闲"
        case .standby: "待机动作"
        case .thinking: "思考"
        case .celebrating: "完成"
        case .waitingForApproval: "等你确认"
        case .playing: "娱乐"
        case .coding: "敲代码"
        case .searching: "搜索"
        }
    }

    init(call: ToolCall) {
        if ImageGenCard.tools.contains(call.displayName) || call.displayName == "send_voice_message" {
            self = .playing
            return
        }
        switch StepKind(tool: call.name) {
        case .webSearch, .webFetch, .search: self = .searching
        case .commands, .code, .edit, .write: self = .coding
        default: self = .resting
        }
    }
}

enum DeskPetStyle: Equatable {
    case kuroCat, custom(StoredDeskPet)

    static let builtIn: [Self] = [.kuroCat]

    var id: String {
        switch self {
        case .kuroCat: "kuroCat"
        case .custom(let pet): pet.id.uuidString
        }
    }

    @MainActor
    init?(id: String, library: DeskPetLibrary) {
        let styles = library.styles
        guard let selected = styles.first(where: { $0.id == id }) ?? styles.first else { return nil }
        self = selected
    }

    var usesKuroCat: Bool {
        switch self {
        case .kuroCat: true
        case .custom(let pet): pet.hasSkin
        }
    }

    func dimensions(for side: CGFloat) -> CGSize {
        guard case .custom(let pet) = self else { return CGSize(width: side, height: side) }
        let edge = CGFloat(max(pet.width, pet.height))
        return CGSize(width: side * CGFloat(pet.width) / edge, height: side * CGFloat(pet.height) / edge)
    }

    var title: Text {
        switch self {
        case .kuroCat: Text("KuroCat 小黑猫")
        case .custom(let pet): Text(verbatim: pet.name)
        }
    }

    @MainActor @ViewBuilder
    var thumbnail: some View {
        switch self {
        case .kuroCat:
            Image("DeskKuroCat-rest").resizable().scaledToFit()
        case .custom(let pet):
            CustomDeskPet(pet: pet, thumbnail: true).id(pet.id)
        }
    }

    @MainActor @ViewBuilder
    func sprite(activity: PetActivity, stroke: KuroCatStroke = KuroCatStroke(),
                dragPosition: CGPoint? = nil, usesWorkshopScene: Bool = false) -> some View {
        switch self {
        case .kuroCat:
            if usesWorkshopScene || DeskPetLibrary.shared.keyboard != nil {
                DraggableKuroCat(keyboard: DeskPetLibrary.shared.keyboard, activity: activity, stroke: stroke,
                                 dragPosition: dragPosition)
                    .transition(.identity)
            } else {
                KuroCatSprite(activity: activity, stroke: stroke).transition(.identity)
            }
        case .custom(let pet):
            if pet.hasSkin, let skin = DeskPetLibrary.shared.skinJSON(for: pet) {
                KuroWorkshopScene(skin: skin, keyboard: DeskPetLibrary.shared.keyboard,
                                  activity: activity.workshopName, stroke: stroke, dragPosition: dragPosition)
                    .id(pet.id).transition(.identity)
            } else {
                CustomDeskPet(pet: pet, standby: activity == .standby).id(pet.id).transition(.identity)
            }
        }
    }
}

/// Use the same animated rig throughout a conversation, including drag and landing.
private struct DraggableKuroCat: View {
    let keyboard: WorkshopKeyboard?
    let activity: PetActivity
    let stroke: KuroCatStroke
    let dragPosition: CGPoint?
    @State private var ready = false

    var body: some View {
        ZStack {
            if !ready {
                KuroCatSprite(activity: activity, stroke: stroke)
            }
            KuroWorkshopScene(skin: nil, keyboard: keyboard, activity: activity.workshopName, stroke: stroke,
                              dragPosition: dragPosition, onReady: { ready = $0 })
                .opacity(ready ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

enum PetDefaults {
    static let style = "dsh.deskPet.style"
    static let enabled = "dsh.deskPet.enabled"
    static let standby = "dsh.deskPet.standby"
    static let initialStyle = "kuroCat"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabled) }
    @MainActor
    static var kuroCatSelected: Bool {
        let selected = UserDefaults.standard.string(forKey: style) ?? initialStyle
        return DeskPetStyle(id: selected, library: .shared)?.usesKuroCat == true
    }

    @MainActor
    static var kuroCatEnabled: Bool {
        isEnabled && kuroCatSelected
    }
    static let size = "dsh.deskPet.size"
    static let x = "dsh.deskPet.x"
    static let y = "dsh.deskPet.y"
    static let sizes = 44.0...176.0
    static let initialSize = 56.0
}

struct DeskPetObstacles: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func deskPetObstacle() -> some View {
        anchorPreference(key: DeskPetObstacles.self, value: .bounds) { [$0] }
    }
}

/// Persist a fraction of the travel, and project it onto the nearest clear spot.
private struct PetBounds {
    let area: CGSize
    let dimensions: CGSize
    let obstacles: [CGRect]
    let footprint: CGRect
    private let inset: CGFloat = 8
    private var left: CGFloat { inset + dimensions.width / 2 }
    private var top: CGFloat { inset + dimensions.height / 2 }
    private var dx: CGFloat { max(0, area.width - 2 * left) }
    private var dy: CGFloat { max(0, area.height - 2 * top) }

    var fits: Bool { area.width >= 2 * left && area.height >= 2 * top }

    private func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(left + dx, max(left, point.x)), y: min(top + dy, max(top, point.y)))
    }

    func center(x: Double, y: Double) -> CGPoint? {
        nearest(CGPoint(x: left + dx * CGFloat(x.isFinite ? x : 0),
                        y: top + dy * CGFloat(y.isFinite ? y : 1)))
    }

    func nearest(_ point: CGPoint) -> CGPoint? {
        let desired = clamp(point)
        let blocked = obstacles.filter { !$0.isEmpty }.map { obstacle in
            let gap: CGFloat = 2
            return CGRect(x: obstacle.minX - footprint.maxX * dimensions.width - gap,
                          y: obstacle.minY - footprint.maxY * dimensions.height - gap,
                          width: obstacle.width + footprint.width * dimensions.width + 2 * gap,
                          height: obstacle.height + footprint.height * dimensions.height + 2 * gap)
        }
        func isClear(_ point: CGPoint) -> Bool {
            !blocked.contains { point.x > $0.minX && point.x < $0.maxX && point.y > $0.minY && point.y < $0.maxY }
        }
        if isClear(desired) { return desired }
        let xs = [desired.x, left, left + dx] + blocked.flatMap { [$0.minX, $0.maxX] }
        let ys = [desired.y, top, top + dy] + blocked.flatMap { [$0.minY, $0.maxY] }
        func distance(_ point: CGPoint) -> CGFloat {
            let x = point.x - desired.x
            let y = point.y - desired.y
            return x * x + y * y
        }
        return xs.flatMap { x in ys.map { y in clamp(CGPoint(x: x, y: y)) } }
            .filter(isClear).min { distance($0) < distance($1) }
    }

    func fractions(at center: CGPoint, x: Double, y: Double) -> (Double, Double) {
        (dx > 0 ? Double((center.x - left) / dx) : x,
         dy > 0 ? Double((center.y - top) / dy) : y)
    }
}

private struct PetHitArea: Shape {
    let footprint: CGRect

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.midX + footprint.minX * rect.width,
                    y: rect.midY + footprint.minY * rect.height,
                    width: footprint.width * rect.width,
                    height: footprint.height * rect.height))
    }
}

struct DeskPetLayer: View {
    let model: SessionModel
    let obstacles: [Anchor<CGRect>]
    let covered: Bool
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PetDefaults.enabled) private var enabled = false
    @AppStorage(PetDefaults.style) private var style = PetDefaults.initialStyle

    var body: some View {
        if enabled && scenePhase == .active && !covered,
           let selected = DeskPetStyle(id: style, library: .shared) {
            ActiveDeskPet(model: model, obstacles: obstacles, style: selected)
        }
    }
}

private struct ActiveDeskPet: View {
    let model: SessionModel
    let obstacles: [Anchor<CGRect>]
    let style: DeskPetStyle
    @Environment(AppModel.self) private var app
    @Environment(\.botTimeline) private var bot
    @AppStorage(PetDefaults.size) private var size = PetDefaults.initialSize
    @AppStorage(PetDefaults.x) private var x = 0.0
    @AppStorage(PetDefaults.y) private var y = 1.0
    @Environment(\.layoutDirection) private var layoutDirection
    @Namespace private var canvas
    @GestureState private var drag: DragGesture.Value? = nil
    @State private var celebrating: Int?

    private var waitingForUser: Bool {
        app.isWaiting(model.sessionId)
    }

    private var roomRelays: [RoomRelay] {
        guard bot?.room == true else { return [] }
        return model.items.compactMap { item in
            guard case .assistant(let turn, let blocks, _, _) = item,
                  let relay = RoomRelay(blocks: blocks) else { return nil }
            if let end = model.forkBoundary(turn: turn), end <= model.deskPetLiveAfter {
                // A round can still be speaking when its enclosing session is reopened.
                guard app.botTeam.relayRows[relay.call.id]?["active"].bool == true ||
                      app.botTeam.round(relay.call.id) != nil else { return nil }
            }
            return relay
        }
    }

    private var working: Bool {
        model.deskPetWorking || roomRelays.contains { relay in
            if let rows = app.botTeam.relayRows[relay.call.id] { return rows["active"].bool == true }
            return !relay.settled && app.botTeam.round(relay.call.id) != nil
        }
    }

    private var completion: Int? {
        guard !working, let seq = model.deskPetCompletion else { return nil }
        guard bot?.room == true else { return seq }
        guard let last = roomRelays.last, last.settled, !last.call.isError, !last.broken else { return nil }
        let replies = app.botTeam.replies(of: last)
        let incomplete = ["failed", "stopped", "missed", "cut"]
        guard replies.contains(where: { $0["kind"].isNull }),
              !replies.contains(where: { incomplete.contains($0["kind"].string ?? "") }) else { return nil }
        return seq
    }

    private var activity: PetActivity {
        if waitingForUser { return .waitingForApproval }
        guard working else {
            return celebrating != nil && celebrating == completion && drag == nil ? .celebrating : .resting
        }
        var calls: [AssistantBlock] = []
        if case .assistant(_, let blocks, _, nil)? = model.items.last(where: {
            if case .assistant = $0 { return true }
            return false
        }) { calls = blocks }
        return (calls + model.live).reduce(.thinking) { state, block in
            guard case .tool(let call) = block, !call.finished else { return state }
            let activity = PetActivity(call: call)
            return activity.rawValue > state.rawValue ? activity : state
        }
    }

    private func placement(in geometry: GeometryProxy, x: Double) -> (PetBounds, CGPoint)? {
        let unit = style.dimensions(for: 1)
        let available = min((geometry.size.width - 16) / unit.width, (geometry.size.height - 16) / unit.height)
        let preferred = size.isFinite ? min(max(size, PetDefaults.sizes.lowerBound), PetDefaults.sizes.upperBound) : PetDefaults.initialSize
        let side = min(available, CGFloat(preferred))
        let minimumSide: CGFloat = 28
        guard side >= minimumSide else { return nil }
        let blocked = obstacles.map { geometry[$0] }

        // The padded atlas is larger than its visible cat and keyboard across all poses.
        let footprint = style == .kuroCat
            ? CGRect(x: -0.34, y: -0.29, width: 0.68, height: 0.70)
            : CGRect(x: -0.5, y: -0.5, width: 1, height: 1)
        let candidates = [side] + Array(stride(from: (side / 4).rounded(.down) * 4, through: minimumSide, by: -4))
        for candidate in candidates {
            let bounds = PetBounds(area: geometry.size, dimensions: style.dimensions(for: candidate), obstacles: blocked, footprint: footprint)
            if bounds.fits, let center = bounds.center(x: x, y: y) {
                return (bounds, center)
            }
        }
        return nil
    }

    private func dragTarget(_ value: DragGesture.Value, origin: CGPoint) -> CGPoint {
        CGPoint(x: origin.x + value.translation.width, y: origin.y + value.translation.height)
    }

    var body: some View {
        GeometryReader { geometry in
            let physicalX = layoutDirection == .rightToLeft ? 1 - x : x
            if let (bounds, origin) = placement(in: geometry, x: physicalX) {
                let current = activity
                let center = drag.flatMap { bounds.nearest(dragTarget($0, origin: origin)) } ?? origin
                let dragPosition = drag.map { value in
                    CGPoint(x: value.translation.width / bounds.dimensions.width,
                            y: value.translation.height / bounds.dimensions.height)
                }
                LiveDeskPet(style: style, activity: current, composer: model.composer,
                            dragPosition: dragPosition)
                    .frame(width: bounds.dimensions.width, height: bounds.dimensions.height)
                    .contentShape(PetHitArea(footprint: bounds.footprint))
                    .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .named(canvas))
                        .updating($drag) { value, state, _ in state = value }
                        .onEnded { value in
                            guard let end = bounds.nearest(dragTarget(value, origin: origin)) else { return }
                            let (nextX, nextY) = bounds.fractions(at: end, x: physicalX, y: y)
                            x = layoutDirection == .rightToLeft ? 1 - nextX : nextX
                            y = nextY
                        })
                    .accessibilityLabel(Text("桌宠"))
                    .accessibilityValue(Text(current.title))
                    .position(center)
            }
        }
        .coordinateSpace(name: canvas)
        .task(id: celebrationCandidate) {
            guard let seq = celebrationCandidate else { return }
            // Allow a queued prompt or approval arriving with the turn end to take precedence.
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard !Task.isCancelled, celebrationCandidate == seq, model.consumeDeskPetCompletion(seq) else { return }
            celebrating = seq
            do { try await Task.sleep(for: .seconds(2 * Double(KuroMotion.hop.frameCount) / PetAtlas.framesPerSecond)) } catch { return }
            if celebrating == seq { celebrating = nil }
        }
        .onChange(of: celebrationCandidate) { _, candidate in
            if candidate != celebrating { celebrating = nil }
        }
    }

    private var celebrationCandidate: Int? {
        guard !waitingForUser, drag == nil else { return nil }
        return completion
    }
}

struct DeskPetSettingsPage: View {
    var onCreate: (() -> Void)?
    var onRevise: ((StoredDeskPet.CreationOrigin) -> Void)?
    @Environment(AppModel.self) private var app
    @State private var choosingFile = false
    @State private var importing = false
    @State private var importPreview: DeskPetLibrary.ImportPreview?
    @State private var pastingLink = false
    @State private var workLink = ""
    @AppStorage(PetDefaults.standby) private var standbyEnabled = true
    @AppStorage(PetDefaults.enabled) private var enabled = false
    @AppStorage(PetDefaults.style) private var style = PetDefaults.initialStyle
    @AppStorage(PetDefaults.size) private var size = PetDefaults.initialSize
    @AppStorage(PetDefaults.x) private var x = 0.0
    @AppStorage(PetDefaults.y) private var y = 1.0

    var body: some View {
        let selected = DeskPetStyle(id: style, library: .shared)
        List {
            Section {
                Toggle("显示桌宠", isOn: Binding(get: { enabled && selected != nil }, set: { enabled = $0 }))
                    .disabled(selected == nil)
                Toggle("待机动作", isOn: $standbyEnabled)
            }
            .groupedRow()
            Section("桌宠外观") {
                DeskPetGallery(style: $style, enabled: $enabled, onRevise: onRevise)
            }
            .groupedRow()
            Section {
                Button {
                    workLink = ""
                    pastingLink = true
                } label: {
                    actionLabel("从作品链接安装", icon: "link", enabled: !importing)
                }
                .disabled(importing)
                Button { choosingFile = true } label: {
                    actionLabel("导入宠物", icon: "square.and.arrow.down", enabled: !importing)
                }
                .disabled(importing)
                Button {
                    onCreate?()
                    app.newSessionRequest = NewSessionRequest(draft: DeskPetCreation.draft, createsDeskPet: true)
                } label: {
                    actionLabel("用 AI 创建宠物", icon: "sparkles", enabled: !app.workspaces.isEmpty)
                }
                .disabled(app.workspaces.isEmpty)
            }
            .groupedRow()
            Section {
                Link("KuroCat 官网", destination: AppLinks.fromApp(KuroWorkshop.homepage))
                Link("KuroCat 工坊", destination: AppLinks.fromApp(WorkshopCredit.site))
                Link("KuroCat GitHub", destination: KuroWorkshop.repository)
            }
            .groupedRow()
            if let keyboard = DeskPetLibrary.shared.keyboard {
                Section("键盘主题") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: keyboard.credit.title)
                        WorkshopAuthor(credit: keyboard.credit)
                    }
                    Button("恢复默认键盘") {
                        do { try DeskPetLibrary.shared.selectKeyboard(nil) }
                        catch { app.showToast(error.localizedDescription, tone: .warning) }
                    }
                }
                .groupedRow()
            }
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("大小")
                    Slider(value: $size, in: PetDefaults.sizes, step: 4) { Text("大小") }
                        .tint(Palette.link)
                }
                Button("重置位置") { x = 0; y = 1 }
            } footer: {
                Text("桌宠显示在本机会话和 Bot 聊天中。拖动它可改变位置。")
            }
            .groupedRow()
            if enabled, let selected {
                Section {
                    HStack {
                        Spacer(minLength: 0)
                        selected.sprite(activity: .resting)
                            .frame(width: CGFloat(size), height: CGFloat(size))
                            .accessibilityHidden(true)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                }
                .groupedRow()
            }
        }
        .groupedList()
        .inkTint()
        .navigationTitle("桌宠")
        .navigationBarTitleDisplayMode(.inline)
        .alert("从作品链接安装", isPresented: $pastingLink) {
            TextField("工坊作品链接", text: $workLink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("取消", role: .cancel) {}
            Button("预览") {
                let link = workLink
                runImport {
                    let asset = try await KuroWorkshop.asset(from: link)
                    let library = DeskPetLibrary.shared
                    importPreview = try await library.prepareImport(asset)
                }
            }
            .disabled(workLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: DeskPetLibrary.importTypes + KuroWorkshop.importTypes) { result in
            runImport {
                let file = try result.get()
                if KuroWorkshop.Kind(rawValue: file.pathExtension.lowercased()) != nil {
                    let asset = try await KuroWorkshop.asset(at: file)
                    importPreview = try await DeskPetLibrary.shared.prepareImport(asset)
                } else {
                    try await DeskPetLibrary.shared.importFile(file)
                    app.showToast(String(localized: "宠物已加入桌宠外观"))
                }
            }
        }
        .sheet(item: $importPreview) { preview in
            SheetStack { DeskPetImportPreview(preview: preview) }.sheetNotices()
        }
    }

    private func runImport(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !importing else { return }
        importing = true
        Task {
            defer { importing = false }
            do { try await operation() }
            catch is CancellationError { }
            catch {
                if (error as NSError).code != NSUserCancelledError {
                    app.showToast(error.localizedDescription, tone: .warning)
                }
            }
        }
    }

    private func actionLabel(_ title: LocalizedStringKey, icon: String, enabled: Bool = true) -> some View {
        Label(title, systemImage: icon)
            .foregroundStyle(enabled ? Palette.ink : Palette.secondary)
    }
}

private struct CustomDeskPet: View {
    let pet: StoredDeskPet
    var thumbnail = false
    var standby = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: UIImage?

    var body: some View {
        Color.clear.overlay {
            if let image {
                let breathing = standby && !reduceMotion
                TimelineView(.animation(minimumInterval: 1.0 / 8, paused: !breathing)) { tick in
                    let breath = breathing ? 0.98 + 0.02 * cos(tick.date.timeIntervalSinceReferenceDate * 2) : 1
                    Picture(image: image, contentMode: .fit).scaleEffect(x: 1, y: CGFloat(breath), anchor: .bottom)
                }
            }
        }
        .task(id: pet.imageRevision ?? pet.id) {
            let url = DeskPetLibrary.shared.imageURL(for: pet)
            let preview = thumbnail
            let picture = await Task.detached(priority: .userInitiated) {
                DeskPetLibrary.picture(at: url, thumbnail: preview)
            }.value
            if !Task.isCancelled { image = picture }
        }
    }
}

private struct PetAtlas: View {
    static let framesPerSecond = 24.0
    let asset: String
    let frameCount: Int
    let start: Date
    let repeats: Bool
    var key: KuroCatKey? = nil
    var refreshRate = PetAtlas.framesPerSecond

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / refreshRate)) { tick in
            let elapsed = max(0, tick.date.timeIntervalSince(start)) * Self.framesPerSecond
            let phase = repeats ? elapsed.truncatingRemainder(dividingBy: Double(frameCount)) : elapsed
            let frame = Int(min(Double(frameCount - 1), phase))
            Canvas { context, size in
                let side = min(size.width, size.height)
                let viewport = CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2,
                                      width: side, height: side)
                let columns = key.map { KuroCatKey.rows[$0.row].count } ?? Int(ceil(sqrt(Double(frameCount))))
                let rows = key == nil ? (frameCount + columns - 1) / columns : frameCount
                let column = key?.slot ?? frame % columns
                let row = key == nil ? frame / columns : frame
                let atlas = CGRect(x: viewport.minX - CGFloat(column) * side,
                                   y: viewport.minY - CGFloat(row) * side,
                                   width: CGFloat(columns) * side,
                                   height: CGFloat(rows) * side)
                var clipped = context
                clipped.clip(to: Path(viewport))
                let spriteSheet = clipped.resolve(Image(asset).interpolation(.high))
                clipped.draw(spriteSheet, in: atlas)
            }
        }
    }
}

/// The timer belongs to the visible pet. Its identity changes whenever it must wake or rearm.
private struct LiveDeskPet: View {
    private struct IdleInput: Equatable {
        let style: String
        let touch: Int
        let input: Int
    }

    let style: DeskPetStyle
    let activity: PetActivity
    let composer: ComposerModel
    var dragPosition: CGPoint?
    @Environment(\.deskPetTouches) private var touches
    @AppStorage(PetDefaults.standby) private var standbyEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var standingBy: IdleInput?

    private var idleInput: IdleInput? {
        guard standbyEnabled, !reduceMotion, scenePhase == .active,
              activity == .resting, dragPosition == nil, touches?.pressed != true else { return nil }
        return IdleInput(style: style.id, touch: touches?.revision ?? 0, input: composer.deskPetInputRevision)
    }

    var body: some View {
        let input = idleInput
        let current = input != nil && standingBy == input ? PetActivity.standby : activity
        style.sprite(activity: current, stroke: composer.kuroCatStroke,
                     dragPosition: dragPosition, usesWorkshopScene: true)
            .task(id: input) {
                guard !Task.isCancelled else { return }
                standingBy = nil
                guard let input else { return }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard !Task.isCancelled, idleInput == input else { return }
                standingBy = input
            }
    }
}

struct DraftDeskPet: View {
    let composer: ComposerModel
    @AppStorage(PetDefaults.enabled) private var enabled = false
    @AppStorage(PetDefaults.style) private var style = PetDefaults.initialStyle
    @AppStorage(PetDefaults.size) private var size = PetDefaults.initialSize

    var body: some View {
        if enabled, let selected = DeskPetStyle(id: style, library: .shared) {
            LiveDeskPet(style: selected, activity: .resting, composer: composer)
                .frame(width: CGFloat(min(size, 72)), height: CGFloat(min(size, 72)))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 12)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }
}

private enum KuroMotion: String {
    case idle, left, right, think, search, hop

    var frameCount: Int {
        switch self {
        case .left, .right: 10
        case .idle, .think, .search: 36
        case .hop: 25
        }
    }
}

private struct KuroCatSprite: View {
    let activity: PetActivity
    let stroke: KuroCatStroke
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var tap: KuroCatKey?
    @State private var keyLabel: String?
    @State private var tapStart = Date()
    @State private var pendingKeys: [KuroCatKey] = []

    var body: some View {
        Group {
            if reduceMotion || scenePhase != .active {
                Image("DeskKuroCat-rest").resizable().interpolation(.high).scaledToFit()
            } else if let tap {
                PetAtlas(asset: "DeskKuroCat-keys-\(tap.row)", frameCount: KuroCatKey.frames,
                         start: tapStart, repeats: false, key: tap)
            } else if activity == .resting || activity == .waitingForApproval {
                Image("DeskKuroCat-rest").resizable().interpolation(.high).scaledToFit()
            } else {
                KuroCatActivity(activity: activity).id(activity)
            }
        }
        .overlay {
            GeometryReader { geometry in
                if scenePhase == .active, let keyLabel {
                    let side = min(geometry.size.width, geometry.size.height)
                    Text(verbatim: keyLabel)
                        .font(.system(size: min(10, side * 0.22), weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .foregroundStyle(Palette.ink)
                        .frame(width: side * 0.34, height: side * 0.24)
                        .background(Palette.field, in: RoundedRectangle(cornerRadius: 4))
                        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Palette.stroke) }
                        .position(x: geometry.size.width / 2 + side * 0.17, y: geometry.size.height / 2 - side * 0.17)
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
        .onChange(of: stroke.revision) { previous, revision in
            guard scenePhase == .active else { return }
            pendingKeys.append(contentsOf: stroke.keys.suffix(revision &- previous))
            if pendingKeys.count > 64 { pendingKeys.removeFirst(pendingKeys.count - 64) }
            if tap == nil || Date().timeIntervalSince(tapStart) >= 0.085 { playNextKey() }
        }
        .task(id: tapStart) {
            guard keyLabel != nil else { return }
            do {
                try await Task.sleep(for: .milliseconds(85))
                try Task.checkCancellation()
                if !pendingKeys.isEmpty {
                    playNextKey()
                    return
                }
                try await Task.sleep(for: .milliseconds(165))
                try Task.checkCancellation()
                tap = nil
                try await Task.sleep(for: .milliseconds(350))
                try Task.checkCancellation()
                keyLabel = nil
            } catch { }
        }
    }

    private func playNextKey() {
        guard !pendingKeys.isEmpty else { return }
        let key = pendingKeys.removeFirst()
        tapStart = Date()
        tap = key
        keyLabel = key.label
    }
}

private struct KuroCatActivity: View {
    let activity: PetActivity
    @State private var start = Date()

    private var motion: KuroMotion {
        switch activity {
        case .resting, .standby, .waitingForApproval: .idle
        case .thinking: .think
        case .coding: .left
        case .searching: .search
        case .playing, .celebrating: .hop
        }
    }

    var body: some View {
        PetAtlas(asset: "DeskKuroCat-\(motion.rawValue)", frameCount: motion.frameCount,
                 start: start, repeats: true, refreshRate: activity == .standby ? 8 : PetAtlas.framesPerSecond)
    }
}
