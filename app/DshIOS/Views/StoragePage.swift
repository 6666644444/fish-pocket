import SwiftUI

/// 设置 → 关于 → 存储: what the app keeps on the phone and which part of it can be thrown away.
/// The cache half is every file the app or the engine writes again on demand — clearing it costs
/// a re-download or a recompile, nothing else — so it is offered here. The data half is the
/// conversation itself (attachments, session records): it only reports a size, because deleting
/// it is a question about a conversation, not about a cache.
struct StoragePage: View {
    @Environment(AppModel.self) private var app
    /// Sizes by `Entry.id`; missing until the first measurement answers.
    @State private var sizes: [String: Int64] = [:]
    @State private var confirming = false
    @State private var target: Entry?
    @State private var clearing: String?

    var body: some View {
        List {
            Section {
                ForEach(Entry.caches) { entry in row(entry) }
            } header: {
                Text("缓存")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("删掉的文件在用到时会重新生成或重新下载，会话和已经发出去的消息不受影响。")
                    Text("语音消息清掉后要重新合成，会再消耗一次用量。")
                }
            }

            Section {
                ForEach(Entry.data) { entry in row(entry) }
            } header: {
                Text("数据")
            } footer: {
                Text("这些是对话内容本身，这里只显示占用，不提供清理。")
            }
        }
        .navigationTitle("存储")
        .navigationBarTitleDisplayMode(.inline)
        .task { await measure() }
        .confirmationDialog("清理缓存？", isPresented: $confirming, titleVisibility: .visible) {
            Button("清理", role: .destructive) {
                guard let target else { return }
                Task { await clear(target) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删掉的文件在用到时会重新生成或重新下载，会话和已经发出去的消息不受影响。")
        }
        .onChange(of: confirming) { _, shown in
            if !shown { target = nil }
        }
    }

    private func row(_ entry: Entry) -> some View {
        HStack(spacing: 8) {
            Text(entry.title)
            Spacer(minLength: 8)
            Text(size(sizes[entry.id]))
                .foregroundStyle(Palette.secondary)
                .monospacedDigit()
            if entry.clearable {
                Button("清理") {
                    Haptics.tap()
                    target = entry
                    confirming = true
                }
                .buttonStyle(.borderless)
                .disabled(clearing != nil || (sizes[entry.id] ?? 0) == 0)
            }
        }
    }

    private func size(_ value: Int64?) -> String {
        guard let value else { return "…" }
        return value == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func measure() async {
        var next: [String: Int64] = [:]
        for entry in Entry.caches + Entry.data {
            next[entry.id] = await Self.footprint(of: entry.url)
        }
        sizes = next
    }

    private func clear(_ entry: Entry) async {
        clearing = entry.id
        await Self.empty(entry.url)
        sizes[entry.id] = await Self.footprint(of: entry.url)
        clearing = nil
        Haptics.success()
        app.showToast(String(localized: "已清理"))
    }

    /// Allocated bytes under a folder, as 关于 counts them; 0 when it is not there.
    nonisolated static func footprint(of url: URL) async -> Int64 {
        await Task.detached(priority: .utility) {
            guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
            var total: Int64 = 0
            while let file = walker.nextObject() as? URL {
                total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
            }
            return total
        }.value
    }

    /// Removes what is inside, not the folder itself: the caches write into it again.
    nonisolated static func empty(_ url: URL) async {
        await Task.detached(priority: .utility) {
            let files = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            for file in files { try? FileManager.default.removeItem(at: file) }
        }.value
    }

    /// One folder the page reports on. The paths are the ones the features themselves write to
    /// (`PluginStoreCache`, `MiniAppServer`, `VoiceMessages`, `SentAnimations`, dsh-image-gen),
    /// so nothing new has to be taught where they live.
    struct Entry: Identifiable {
        let id: String
        let title: String
        let url: URL
        /// The folder is a derivative: removing it costs a rebuild or a download, nothing else.
        let clearable: Bool

        private static var cacheRoot: URL {
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        }

        private static var engineHome: URL { EnginePaths.dshHome }

        static var caches: [Entry] {
            [
                Entry(id: "plugin-store", title: String(localized: "插件图标与索引"),
                      url: cacheRoot.appendingPathComponent("plugin-store", isDirectory: true), clearable: true),
                Entry(id: "mini-apps", title: String(localized: "Mini App 编译产物"),
                      url: cacheRoot.appendingPathComponent("miniapp-compiled", isDirectory: true), clearable: true),
                Entry(id: "voice-messages", title: String(localized: "语音消息"),
                      url: cacheRoot.appendingPathComponent("voice-messages", isDirectory: true), clearable: true),
                Entry(id: "request-images", title: String(localized: "图片请求缓存"),
                      url: engineHome.appendingPathComponent("cache", isDirectory: true)
                          .appendingPathComponent("attachments", isDirectory: true)
                          .appendingPathComponent("request-images", isDirectory: true), clearable: true),
            ]
        }

        static var data: [Entry] {
            [
                Entry(id: "attachments", title: String(localized: "附件"),
                      url: engineHome.appendingPathComponent("attachments", isDirectory: true), clearable: false),
                Entry(id: "sessions", title: String(localized: "会话记录"),
                      url: engineHome.appendingPathComponent("sessions", isDirectory: true), clearable: false),
                // The engine keeps only a still of every image it stores; the animation a message
                // went out with lives here alone, so clearing it would turn all of them into stills
                // for good. Not a cache: shown for its size only.
                Entry(id: "sent-animations", title: String(localized: "发出的动图"),
                      url: cacheRoot.appendingPathComponent("sent-animations", isDirectory: true), clearable: false),
            ]
        }
    }
}
