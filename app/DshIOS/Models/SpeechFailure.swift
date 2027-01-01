import Foundation

/// Shared guidance for a failed hold or call. Preserve typed service errors,
/// never display raw provider bodies or change the selected account or key.
struct SpeechFailure {
    enum Action { case settings, microphone, retry }
    let message: String
    let action: Action

    init(_ error: Error) {
        let connection = String(localized: "语音服务连接失败，请检查网络后再试。")
        let unavailable = String(localized: "语音服务暂时无响应，请稍后再试。")
        let input = String(localized: "麦克风不可用，请检查权限和音频设备。")
        let pair: (String, Action)
        switch error {
        case let detail as VoiceError:
            switch detail {
            case .microphoneDenied: pair = (detail.localizedDescription, .microphone)
            case .noMicrophone: pair = (input, .retry)
            case .network: pair = (connection, .retry)
            case .server: pair = (unavailable, .retry)
            case .rejected, .noQuota, .fishPocketBalance, .fishPocketSignedOut:
                pair = (detail.localizedDescription, .settings)
            case .busy, .fishPocketBusy, .fishPocketUnavailable, .timedOut:
                pair = (detail.localizedDescription, .retry)
            }
        case let detail as DeepSeekSpeechError:
            switch detail {
            case .noCredential, .rejected, .accountRefused, .noBalance:
                pair = (detail.localizedDescription, .settings)
            case .server: pair = (unavailable, .retry)
            case .network: pair = (connection, .retry)
            case .busy, .tooLong: pair = (detail.localizedDescription, .retry)
            }
        case let detail as CallError:
            switch detail {
            case .synthesis: pair = (unavailable, .retry)
            case .noAnswer: pair = (detail.localizedDescription, .retry)
            case .microphone: pair = (input, .retry)
            default: pair = (detail.localizedDescription, .settings)
            }
        case is VoiceInput.NotConfigured: pair = (String(localized: "语音输入还没有设置"), .settings)
        case is URLError: pair = (connection, .retry)
        default: pair = (unavailable, .retry)
        }
        message = pair.0
        action = pair.1
    }
}
