import SwiftUI

/// 存储空间 → 清理缓存: the caches, each with its size, ticked to be cleared. Everything here is
/// written again on demand, so the list says what clearing costs instead of what it keeps.
struct ClearCachePage: View {
    @Environment(AppModel.self) private var app
    let usage: StorageUsage

    @State private var selection: Set<String> = []
    @State private var sizes: [String: Int64] = [:]
    @State private var confirming = false
    @State private var clearing = false

    private var items: [StorageFootprint.Cache] { StorageFootprint.Cache.allCases }

    private var selectedBytes: Int64 {
        items.filter { selection.contains($0.id) }.reduce(0) { $0 + (sizes[$1.id] ?? 0) }
    }

    var body: some View {
        List {
            Section {
                ForEach(items) { item in row(item) }
            } header: {
                Text("缓存")
            } footer: {
                Text("语音消息清掉后要重新合成，会再消耗一次用量。")
            }
        }
        .navigationTitle("清理缓存")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { bottomBar }
        .task { await measure() }
        .confirmationDialog("清理缓存？", isPresented: $confirming, titleVisibility: .visible) {
            Button("清理", role: .destructive) { Task { await clear() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删掉的文件在用到时会重新生成或重新下载，会话和已经发出去的消息不受影响。")
        }
    }

    private func row(_ item: StorageFootprint.Cache) -> some View {
        let chosen = selection.contains(item.id)
        return Button {
            Haptics.select()
            if chosen { selection.remove(item.id) } else { selection.insert(item.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(chosen ? Palette.ink : Palette.faint)
                Text(title(item))
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 8)
                Text(StorageFootprint.text(sizes[item.id] ?? 0))
                    .foregroundStyle(Palette.secondary)
                    .monospacedDigit()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(clearing)
    }

    private func title(_ item: StorageFootprint.Cache) -> LocalizedStringKey {
        switch item {
        case .pluginStore: "插件图标与索引"
        case .miniApps: "Mini App 编译产物"
        case .voiceMessages: "语音消息"
        case .requestImages: "图片请求缓存"
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            Button("全选") { selection = Set(items.map(\.id)) }
            Button("取消选择") { selection = [] }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 1) {
                Text("预估")
                    .font(.caption2)
                    .foregroundStyle(Palette.secondary)
                Text(StorageFootprint.text(selectedBytes))
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
            }
            Button("清理") { confirming = true }
                .buttonStyle(.capsule(.primary, height: 38, fill: false))
                .disabled(selection.isEmpty || clearing)
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Palette.background)
    }

    private func measure() async {
        var next: [String: Int64] = [:]
        for item in items { next[item.id] = await StorageFootprint.size(of: item.url) }
        sizes = next
        if selection.isEmpty {
            selection = Set(items.filter { (next[$0.id] ?? 0) > 0 }.map(\.id))
        }
    }

    private func clear() async {
        clearing = true
        for item in items where selection.contains(item.id) {
            await StorageFootprint.empty(item.url)
        }
        await usage.measure()
        await measure()
        clearing = false
        Haptics.success()
        app.showToast(String(localized: "已清理"))
    }
}
