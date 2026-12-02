import SwiftUI

/// 设置 → 存储空间: what the app keeps on the phone, in the shape people know from 微信's
/// 存储空间 — the phone's space at the top, then one card per kind of file, and only the cache
/// one offering 清理. What can be cleared is a derivative something else writes again; the rest
/// is either the conversation itself or the app that runs it, so it is shown for its size only.
struct StoragePage: View {
    @Environment(AppModel.self) private var app
    @State private var usage = Usage()
    @State private var measured = false
    @State private var confirming = false
    @State private var clearing = false

    var body: some View {
        List {
            Section {
                spaceBlock
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 4, trailing: 20))
            }

            ForEach(Kind.allCases, id: \.self) { kind in
                Section { card(kind) }
            }
        }
        .navigationTitle("存储空间")
        .navigationBarTitleDisplayMode(.inline)
        .task { if !measured { await measure() } }
        .confirmationDialog("清理缓存？", isPresented: $confirming, titleVisibility: .visible) {
            Button("清理", role: .destructive) { Task { await clear() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删掉的文件在用到时会重新生成或重新下载，会话和已经发出去的消息不受影响。")
        }
    }

    // MARK: The phone's space

    private var spaceBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { proxy in
                let width = proxy.size.width
                HStack(spacing: 0) {
                    Rectangle().fill(Palette.ink).frame(width: width * fraction(usage.app))
                    Rectangle().fill(Palette.secondary).frame(width: width * fraction(usage.deviceOther))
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
                Text(text(usage.app))
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .monospacedDigit()
                Text(shareLine)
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

    /// How much of the phone the app takes, in the words the page above uses.
    private var shareLine: String {
        guard measured, usage.deviceTotal > 0 else { return " " }
        let percent = Double(usage.app) / Double(usage.deviceTotal) * 100
        let text = percent >= 10 ? String(Int(percent.rounded())) + "%" : String(format: "%.1f%%", percent)
        return String(localized: "占据设备 \(text) 存储空间")
    }

    private func fraction(_ bytes: Int64) -> CGFloat {
        guard usage.deviceTotal > 0 else { return 0 }
        return min(1, max(0, CGFloat(Double(bytes) / Double(usage.deviceTotal))))
    }

    // MARK: One kind of file

    private func card(_ kind: Kind) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(kind.title)
                    .font(.subheadline)
                    .foregroundStyle(Palette.ink)
                Text(text(bytes(kind)))
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .monospacedDigit()
                Text(kind.detail)
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if kind == .cache {
                Button("清理") { confirming = true }
                    .buttonStyle(.capsule(.primary, height: 36, fill: false))
                    .disabled(clearing || usage.cache == 0)
            }
        }
        .padding(.vertical, 6)
    }

    private func bytes(_ kind: Kind) -> Int64 {
        switch kind {
        case .cache: usage.cache
        case .conversation: usage.conversation
        case .necessary: usage.necessary
        }
    }

    private func text(_ value: Int64) -> String {
        measured ? Self.size(value) : "…"
    }

    // MARK: Measuring and clearing

    private func measure() async {
        async let cache = Self.footprint(of: Self.cacheFolders)
        async let conversation = Self.footprint(of: Self.conversationFolders)
        async let engine = Self.footprint(of: [EnginePaths.data])
        async let bundle = Self.footprint(of: [Bundle.main.bundleURL])
        let device = await Task.detached(priority: .utility) { Self.deviceSpace() }.value
        let (cacheBytes, conversationBytes, engineBytes, bundleBytes) = await (cache, conversation, engine, bundle)
        usage = Usage(cache: cacheBytes, conversation: conversationBytes, app: engineBytes + bundleBytes,
                      deviceTotal: device.total, deviceFree: device.free)
        measured = true
    }

    private func clear() async {
        clearing = true
        for folder in Self.cacheFolders { await Self.empty(folder) }
        await measure()
        clearing = false
        Haptics.success()
        app.showToast(String(localized: "已清理"))
    }

    /// Every cache folder the app and the engine write again on demand.
    nonisolated static var cacheFolders: [URL] {
        [cachesRoot.appendingPathComponent("plugin-store", isDirectory: true),
         cachesRoot.appendingPathComponent("miniapp-compiled", isDirectory: true),
         cachesRoot.appendingPathComponent("voice-messages", isDirectory: true),
         EnginePaths.dshHome.appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent("request-images", isDirectory: true)]
    }

    /// The conversation itself: attachments, the records of every turn, and the animated original
    /// of an image a message went out with (the engine keeps only a still, so that copy is the
    /// only one there is). Not a cache: nothing here is offered for clearing.
    nonisolated static var conversationFolders: [URL] {
        [EnginePaths.dshHome.appendingPathComponent("attachments", isDirectory: true),
         EnginePaths.dshHome.appendingPathComponent("sessions", isDirectory: true),
         cachesRoot.appendingPathComponent("sent-animations", isDirectory: true)]
    }

    nonisolated static var cachesRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    /// Allocated bytes under the folders, as 关于 counts them.
    nonisolated static func footprint(of folders: [URL]) async -> Int64 {
        var total: Int64 = 0
        for folder in folders { total += await footprint(of: folder) }
        return total
    }

    nonisolated static func footprint(of folder: URL) async -> Int64 {
        await Task.detached(priority: .utility) {
            guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
            var total: Int64 = 0
            while let file = walker.nextObject() as? URL {
                total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
            }
            return total
        }.value
    }

    /// Removes what is inside, not the folder itself: the caches write into it again.
    nonisolated static func empty(_ folder: URL) async {
        await Task.detached(priority: .utility) {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files { try? FileManager.default.removeItem(at: file) }
        }.value
    }

    /// The phone's own capacity, not the app's.
    nonisolated static func deviceSpace() -> (total: Int64, free: Int64) {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return (Int64(values?.volumeTotalCapacity ?? 0), values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    nonisolated static func size(_ bytes: Int64) -> String {
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: The numbers

    private struct Usage {
        var cache: Int64 = 0
        /// The conversation itself, shown but never cleared from here.
        var conversation: Int64 = 0
        /// Everything the app takes: its own bundle and the engine's data.
        var app: Int64 = 0
        var deviceTotal: Int64 = 0
        var deviceFree: Int64 = 0

        /// What is left once the cache and the conversation are taken out: the app itself, the
        /// engine and the plugins, which cannot go without taking the app with them.
        var necessary: Int64 { max(0, app - cache - conversation) }

        /// The rest of the phone, other than this app.
        var deviceOther: Int64 { max(0, deviceTotal - deviceFree - app) }
    }

    private enum Kind: CaseIterable {
        case cache, conversation, necessary

        var title: LocalizedStringKey {
            switch self {
            case .cache: "缓存"
            case .conversation: "对话数据"
            case .necessary: "必要文件"
            }
        }

        var detail: LocalizedStringKey {
            switch self {
            case .cache:
                "插件图标、图片请求缓存、语音消息和 Mini App 编译产物。清掉后用到时会重新生成或重新下载，会话和已经发出去的消息不受影响；语音消息要重新合成，会再消耗一次用量。"
            case .conversation:
                "附件、会话记录和发出的动图。它们是对话内容本身，这里只显示占用，不提供清理。"
            case .necessary:
                "App 本体、内置引擎和插件。删了 App 就不能运行。"
            }
        }
    }
}
