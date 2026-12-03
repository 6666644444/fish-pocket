import SwiftUI

/// Pinned entry points for the regular plugin installer. An existing install keeps its own files.
enum ChatPlugin: String, CaseIterable, Identifiable {
    case mood = "dsh-feiyu-mood"
    case memeWiki = "dsh-memewiki"
    case fishTone = "dsh-fish-tone"
    case heartbeat = "@kanadego/dsh-heartbeat"
    case fish = "@ssamurias/dsh-fish"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .mood: "鱼的心情"
        case .memeWiki: "梗百科"
        case .fishTone: "人味语气"
        case .heartbeat: "心跳陪伴"
        case .fish: "大肥鱼（自主生长）"
        }
    }

    var symbol: String {
        switch self {
        case .mood: "face.smiling"
        case .memeWiki: "book"
        case .fishTone: "text.bubble"
        case .heartbeat: "heart.text.square"
        case .fish: "fish"
        }
    }

    var installSpec: String {
        switch self {
        case .mood: "dsh-feiyu-mood@0.9.6"
        case .memeWiki: "github:thawline/dsh-memewiki#588ec315a3c231e38e59ee00a79316d8eea2b3cb"
        case .fishTone: "github:MX3a48c5/dsh-fish-tone#b22b071644379ae8abb2640c412eef9ea2de49ee&path:/packages/dsh-fish-tone"
        case .heartbeat: "@kanadego/dsh-heartbeat@2.3.0"
        case .fish: "@ssamurias/dsh-fish@1.1.7"
        }
    }

    /// The bundle switch is the source of truth for native features.
    @MainActor
    func enabled(in manager: PluginManagerModel) -> Bool {
        guard let package = manager.package(rawValue) else { return false }
        guard package.installed, package.enabled, package.error == nil else { return false }
        return package.rows.first(where: { $0.moduleName == rawValue && $0.entryId != nil })?.enabled != false
    }
}

struct ChatPluginPresets: View {
    @Environment(AppModel.self) private var app
    var title: LocalizedStringKey = "聊天插件"

    var body: some View {
        Section(title) {
            ForEach(ChatPlugin.allCases) { item in
                if let package = app.plugins.package(item.rawValue), package.installed {
                    LabeledContent {
                        AppSwitch(
                            isOn: Binding(get: { package.enabled }, set: { enabled in
                                Task { await app.plugins.setEnabled(package, enabled) }
                            }),
                            label: Text(item.title)
                        )
                        .disabled(package.switchLocked || app.plugins.isBusy(package))
                    } label: {
                        if item.enabled(in: app.plugins) {
                            NavigationLink {
                                item.settings
                                    .navigationTitle(item.title)
                                    .navigationBarTitleDisplayMode(.inline)
                                    .environment(\.systemLists, true)
                            } label: {
                                Label(item.title, systemImage: item.symbol)
                            }
                        } else {
                            Label(item.title, systemImage: item.symbol)
                        }
                    }
                } else {
                    Button {
                        app.pluginInstall.openDialog(spec: item.installSpec)
                    } label: {
                        Label(item.title, systemImage: item.symbol)
                    }
                }
            }
        }
        .groupedRow()
    }
}

private extension ChatPlugin {
    @ViewBuilder var settings: some View {
        switch self {
        case .mood: ChatMoodSettings()
        case .memeWiki: ChatMemeWikiSettings()
        case .fishTone: ChatFishToneSettings()
        case .heartbeat: ChatHeartbeatSettings()
        case .fish: ChatFishSettings()
        }
    }
}
