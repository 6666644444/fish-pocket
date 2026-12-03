import SwiftUI

/// 后台保活: the same three switches in 设置 and at the foot of the 活动 tab (`BackgroundKeeper`).
///
/// - 仅在有未完成任务或计划时 (on by default): when to keep the app running off screen, only while
///   the 活动 tab lists work that needs the engine. Off, the whole time it is off screen. It says
///   when the silent audio plays, so it is greyed out while that is off.
/// - 静音音频 (on by default): how, with silent audio. Turning it off asks first.
/// - 任务续跑 (iOS 26+, off by default): the system's continued-processing task, which only ever
///   runs for turns still going when the app leaves the screen.
struct KeepAliveSection: View {
    /// An icon before each switch, as on the rest of 设置.
    var icons = true

    @Environment(AppModel.self) private var app
    @AppStorage(BackgroundKeeper.onDemandKey) private var onDemand = true
    @AppStorage(BackgroundKeeper.enabledKey) private var silentAudio = true
    @AppStorage(BackgroundKeeper.continuedKey) private var continuedProcessing = false
    @State private var confirmingOff = false

    var body: some View {
        Section {
            // Greyed out the switch alone; the label fades with it.
            Toggle(isOn: $onDemand) { label("仅在有未完成任务或计划时", "checklist").opacity(silentAudio ? 1 : 0.4) }
                .disabled(!silentAudio)
            // Turning it off asks first: without it the system may end the engine in the background.
            Toggle(isOn: Binding(get: { silentAudio }, set: { on in
                if on { silentAudio = true } else { confirmingOff = true }
            })) {
                label("静音音频", "speaker.slash")
            }
            // On the row, not the section: from there iOS 18 sets the alert in the header's capitals.
            .alert("关闭静音音频？", isPresented: $confirmingOff) {
                Button("取消", role: .cancel) {}
                // Its own key: the shared 关闭 is "Close", which reads wrong on a switch.
                Button(String(localized: "keepAlive.silentAudio.turnOff", defaultValue: "关闭",
                              comment: "Alert button: turns the silent audio switch off"), role: .destructive) {
                    silentAudio = false
                }
            } message: {
                Text([String(localized: "离开 App 时\(turnsOffScreen)，之后引擎可能被系统暂停，自动化和开发服务器会中断。"),
                      app.chatAppsOffWarning].compactMap { $0 }.joined(separator: "\n"))
            }
            // The system's continued-processing task exists from iOS 26 only.
            if #available(iOS 26.0, *) {
                Toggle(isOn: $continuedProcessing) { label("任务续跑", "hourglass") }
            }
        } header: {
            Text("后台保活")
        } footer: {
            Text([footer, app.chatAppsNote(keepingAlive: silentAudio)].compactMap { $0 }.joined(separator: "\n"))
        }
        .onChange(of: onDemand) { BackgroundKeeper.shared.settingsChanged() }
        .onChange(of: silentAudio) { BackgroundKeeper.shared.settingsChanged() }
        .onChange(of: continuedProcessing) { BackgroundKeeper.shared.settingsChanged() }
    }

    @ViewBuilder
    private func label(_ title: LocalizedStringKey, _ icon: String) -> some View {
        if icons { Label(title, systemImage: icon) } else { Text(title) }
    }

    /// 任务续跑 is on and available (BackgroundKeeper's continued task needs iOS 26).
    private var continuesTurns: Bool {
        guard #available(iOS 26.0, *) else { return false }
        return continuedProcessing
    }

    /// What happens to in-flight turns when nothing keeps the app running.
    private var turnsOffScreen: String {
        continuesTurns
            ? String(localized: "进行中的任务会继续跑完（系统显示进度，可随时停止）")
            : String(localized: "进行中的任务最多再跑约 30 秒")
    }

    private var footer: String {
        if !silentAudio {
            return String(localized: "离开 App 后，\(turnsOffScreen)，之后引擎可能被系统暂停。")
        }
        if onDemand {
            return continuesTurns
                ? String(localized: "「活动」里有进行中的会话、后台任务、开启的自动化或连着的聊天软件时，离开 App 后播放无声音频让它们继续运行，会多耗一些电；都没有时不做额外保活，App 照常被系统暂停，回来时自动恢复。音频被来电等打断时，进行中的任务仍会继续跑完。")
                : String(localized: "「活动」里有进行中的会话、后台任务、开启的自动化或连着的聊天软件时，离开 App 后播放无声音频让它们继续运行，会多耗一些电；都没有时不做额外保活，App 照常被系统暂停，回来时自动恢复。")
        }
        return continuesTurns
            ? String(localized: "离开 App 后一直播放无声音频，没有任务或计划时也保持运行，会多耗一些电。音频被来电等打断时，进行中的任务仍会继续跑完。")
            : String(localized: "离开 App 后一直播放无声音频，没有任务或计划时也保持运行，会多耗一些电。")
    }
}
