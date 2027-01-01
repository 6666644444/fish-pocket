import Foundation

/// Classify an image tool failure locally for the card. Only the reason
/// and safe next action are displayed. No routing, billing or telemetry here.
enum ImageGenFailure: String, CaseIterable {
    case phone, signedOut = "signed-out", moderation, balance, noKey = "no-key", key, setup, model
    case stopped, timeout, network, input, busy, server, request, other

    /// In this order: a provider's own words before the status it came with.
    private static let words: [(ImageGenFailure, String)] = [
        (.phone, "phone_required"),
        (.signedOut, "fish pocket 登录已失效"),
        (.moderation, "sensitivecontent|datainspection|data_inspection|content_policy|moderation_blocked|contentfilter|safety system|prohibited_content|image_safety"),
        (.balance, "insufficient[ _](balance|user_quota|quota|credit)|余额不足|arrearage|accountoverdue|billing_hard_limit|billing_not_active"),
        (.noKey, "requires the .+ api key|尚未配置 api key|未登录："),
        (.key, "invalid_api_key|api key not valid|incorrect api key|authenticationerror"),
        (.setup, "requires a base url|requires a model name|requires an imported workflow|import a comfyui api workflow"),
        (.model, "modelnotopen|model_not_found"),
        (.stopped, ": aborted|^aborted"),
        (.timeout, "timed out|生图超时|did not finish within|etimedout"),
        (.network, #"failed after [\d.]+s:|could not connect|fetch failed"#),
        (.input, "^edit_image |canvas selection|workbench canvas|^generate_images "),
    ]

    init(message: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let known = Self.words.first(where: { text.range(of: $0.1, options: .regularExpression) != nil }) {
            self = known.0
            return
        }
        let status = text.range(of: #"(\(|http )\d{3}\b"#, options: .regularExpression).flatMap { Int(text[$0].suffix(3)) }
        self = switch status {
        case 401?, 403?: .key
        case 402?: .balance
        case 404?: .model
        case 408?, 504?: .timeout
        case 429?: .busy
        case let status? where status >= 500: .server
        case let status? where status >= 400: .request
        default: .other
        }
    }

    /// The provider itself is what stands in the way, so another one gets past it. Not a refusal of
    /// the words or the pictures, nor a call that was wrong or stopped: those fail anywhere.
    var elsewhereHelps: Bool {
        switch self {
        case .balance, .noKey, .key, .setup, .model, .timeout, .network, .busy, .server: true
        case .phone, .signedOut, .moderation, .stopped, .input, .request, .other: false
        }
    }
}
