import Observation
import SwiftUI

/// What the storage page counts: measured once when the page opens, and again after a clear.
/// `progress` follows the real walk — five sizes take the bulk of the time, each one moves the
/// number along — so the page can say how far it has got instead of spinning.
@MainActor
@Observable
final class StorageUsage {
    private(set) var cache: Int64 = 0
    /// The conversation itself, shown but never cleared from here.
    private(set) var conversation: Int64 = 0
    /// Everything the app takes: its own bundle, the engine's data and the caches.
    private(set) var app: Int64 = 0
    private(set) var deviceTotal: Int64 = 0
    private(set) var deviceFree: Int64 = 0
    private(set) var progress: Double = 0
    private(set) var measured = false

    /// What is left once the cache and the conversation are out: the app itself, the engine and
    /// the plugins, which cannot go without taking the app with them.
    var necessary: Int64 { max(0, app - cache - conversation) }

    /// The rest of the phone, this app aside.
    var deviceOther: Int64 { max(0, deviceTotal - deviceFree - app) }

    func measure() async {
        measured = false
        progress = 0.02
        let device = StorageFootprint.deviceSpace()
        deviceTotal = device.total
        deviceFree = device.free
        progress = 0.08
        let bundle = await StorageFootprint.size(of: [Bundle.main.bundleURL])
        progress = 0.34
        let engine = await StorageFootprint.size(of: [EnginePaths.data])
        progress = 0.6
        let caches = await StorageFootprint.size(of: [StorageFootprint.cachesRoot])
        progress = 0.72
        let cache = await StorageFootprint.size(of: StorageFootprint.cacheFolders)
        progress = 0.86
        let conversation = await StorageFootprint.size(of: StorageFootprint.conversationFolders)
        self.cache = cache
        self.conversation = conversation
        app = bundle + engine + caches
        progress = 1
        measured = true
    }
}

/// 设置 → 存储空间: what the app keeps on the phone, in the shape people know from 微信's 存储空间 —
/// the phone's space at the top, then one card per kind of file. The cache card opens the list of
/// what may be cleared; the conversation card opens what takes the room, size only: deleting it
/// is not something the app can do yet.
struct StoragePage: View {
    @Environment(AppModel.self) private var app
    @State private var usage = StorageUsage()
    @State private var route: Route?

    private enum Route: Hashable { case cache, data }

    var body: some View {
        List {
            Section {
                spaceBlock
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 4, trailing: 20))
            }

            Section { cacheCard }
            Section { dataCard }
            Section { necessaryCard }
        }
        .navigationTitle("存储空间")
        .navigationBarTitleDisplayMode(.inline)
        .task { if !usage.measured { await usage.measure() } }
        .navigationDestination(item: $route) { route in
            switch route {
            case .cache: ClearCachePage(usage: usage)
            case .data: DataPage()
            }
        }
    }

    // MARK: The phone's space

    private var spaceBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { proxy in
                let width = proxy.size.width
                HStack(spacing: 0) {
                    if usage.measured {
                        Rectangle().fill(Palette.ink).frame(width: width * fraction(usage.app))
                        Rectangle().fill(Palette.secondary).frame(width: width * fraction(usage.deviceOther))
                    }
                    Rectangle().fill(Palette.control)
                }
            }
            .frame(height: 10)
            .clipShape(Capsule())

            HStack(spacing: 14) {
                legend("Fish Pocket 已用", Palette.ink)
                legend("设备已用", Palette.secondary)
                legend("设备可用", Palette.control)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Fish Pocket 已用空间")
                    .font(.subheadline)
                    .foregroundStyle(Palette.secondary)
                if usage.measured {
                    Text(StorageFootprint.text(usage.app))
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .monospacedDigit()
                } else {
                    Text("正在计算 \(percentText)")
                        .font(.system(size: 33, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                }
                Text(usage.measured ? shareLine : String(localized: "可能需要一些时间，请稍等。"))
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
            }
            .padding(.top, 4)
        }
        .padding(.vertical, 10)
    }

    private func legend(_ title: LocalizedStringKey, _ color: Color) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(color)
                .frame(width: 9, height: 9)
            Text(title)
        }
        .font(.caption2)
        .foregroundStyle(Palette.secondary)
    }

    /// The percentage goes in as a string: a `%` inside a format string is not worth the risk.
    private var percentText: String { "\(Int(usage.progress * 100))%" }

    /// How much of the phone the app takes, in the words the legend uses.
    private var shareLine: String {
        guard usage.deviceTotal > 0 else { return " " }
        let share = Double(usage.app) / Double(usage.deviceTotal) * 100
        let text = share >= 10 ? String(Int(share.rounded())) + "%" : String(format: "%.1f%%", share)
        return String(localized: "占据设备 \(text) 存储空间")
    }

    private func fraction(_ bytes: Int64) -> CGFloat {
        guard usage.deviceTotal > 0 else { return 0 }
        return min(1, max(0, CGFloat(Double(bytes) / Double(usage.deviceTotal))))
    }

    // MARK: The cards

    private var cacheCard: some View {
        card("缓存",
             bytes: usage.cache,
             hint: "插件图标、图片请求缓存、语音消息和 Mini App 编译产物。清掉后用到时会重新生成或重新下载，会话和已经发出去的消息不受影响；语音消息要重新合成，会再消耗一次用量。") {
            Button("清理") { route = .cache }
                .buttonStyle(.capsule(.primary, height: 36, fill: false))
                .disabled(!usage.measured || usage.cache == 0)
        }
    }

    private var dataCard: some View {
        card("对话数据",
             bytes: usage.conversation,
             hint: "附件、会话记录和发出的动图。点开看看占用；删除还没有做，这一页先只用来看。") {
            Button("管理") { route = .data }
                .buttonStyle(.capsule(.secondary, height: 36, fill: false))
                .disabled(!usage.measured)
        }
    }

    private var necessaryCard: some View {
        card("必要文件",
             bytes: usage.necessary,
             hint: "App 本体、内置引擎和插件。删了 App 就不能运行。") { EmptyView() }
    }

    private func card<Action: View>(_ title: LocalizedStringKey, bytes: Int64, hint: LocalizedStringKey, @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(Palette.ink)
                if usage.measured {
                    Text(StorageFootprint.text(bytes))
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .monospacedDigit()
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .frame(height: 34, alignment: .leading)
                }
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            action()
        }
        .padding(.vertical, 6)
    }
}
