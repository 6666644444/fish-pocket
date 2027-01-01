import SwiftUI

/// What dsh-image-gen's tools made, under their row in the conversation: the pictures at full
/// size (tap for the viewer, which saves, shares and marks them up), the provider and model
/// that made them, a placeholder while they are being made, and, when it failed, why, with
/// the way to the settings that fix it. The row above still opens the call's details.
struct ImageGenCard: View {
    let call: ToolCall
    let live: Bool
    @Environment(AppModel.self) private var app

    static let tools: Set<String> = ["generate_image", "generate_images", "edit_image"]
    static func handles(_ call: ToolCall) -> Bool { tools.contains(call.displayName) }

    /// Two to a row, small enough for the narrowest conversation column.
    private static let tile = CGSize(width: 140, height: 140)

    private var batch: Bool { call.displayName == "generate_images" }
    private var expected: Int { batch ? max(1, call.arguments["prompts"].array.count) : 1 }

    var body: some View {
        if !call.finished {
            // A call a finished turn never answered shows nothing here: its row says it stopped.
            if live { placeholder }
        } else if call.isError {
            if call.errorCode != "interrupted" { failure(call.result ?? "") }
        } else {
            results
        }
    }

    // MARK: Making

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 6) {
            if expected == 1 {
                Palette.field
                    .frame(width: placeholderSize.width, height: placeholderSize.height)
                    .overlay { making }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                tiles(count: expected) { _ in Palette.field.overlay { ProgressView() } }
                Text("正在生成 \(expected) 张图片…").font(.footnote).foregroundStyle(Palette.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(call.displayName == "edit_image" ? "正在编辑图片" : "正在生成图片"))
    }

    private var making: some View {
        VStack(spacing: 8) {
            ProgressView()
            Text(call.displayName == "edit_image" ? "正在编辑图片…" : "正在生成图片…")
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
        }
    }

    /// The asked-for shape, so the picture lands where its placeholder was.
    private var placeholderSize: CGSize {
        if let ratio = call.arguments["aspect_ratio"].string ?? call.arguments["size"].string {
            let parts = ratio.split(whereSeparator: { $0 == ":" || $0 == "x" }).compactMap { Double($0) }
            if parts.count == 2, parts[0] > 0, parts[1] > 0 { return ImageGroup.singleSize(CGSize(width: parts[0], height: parts[1])) }
        }
        return ImageGroup.singleSize(CGSize(width: 1, height: 1))
    }

    // MARK: Made

    @ViewBuilder
    private var results: some View {
        let images = call.resultImages.filter { $0.attachmentId != nil }
        VStack(alignment: .leading, spacing: 6) {
            if images.count == 1, let only = images.first {
                AttachmentThumb(attachment: only, size: ImageGroup.singleSize(only))
            } else if !images.isEmpty {
                tiles(count: images.count) { index in AttachmentThumb(attachment: images[index], size: Self.tile) }
            } else if call.meta["kind"].string == "dsh-image-gen-svg" {
                Label(call.meta["savedTo"].string.map { String(localized: "SVG 矢量图已保存到 \($0)") } ?? String(localized: "SVG 矢量图在调用详情里"), systemImage: "square.on.circle")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
            }
            if let caption { Text(caption).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1) }
            ForEach(Array(failures.enumerated()), id: \.offset) { _, line in
                Label(line, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(3)
            }
        }
    }

    /// 「Google Gemini · gemini-3.1-flash-image」: the first image's maker, as the plugin records it.
    /// An OpenAI-compatible channel goes by its own name (「Fish Pocket 账号（Seedream）」).
    private var caption: String? {
        let meta = batch ? call.meta["images"][0] : call.meta
        guard let raw = meta["provider"].string else { return nil }
        let provider = raw == ImageGenProvider.openaiCompat.rawValue && meta["channel"].string != nil
            ? ImageGenChannel.title(of: meta["channel"].string ?? "", in: app.settings.namespace(ImageGenModel.namespace)?["value"] ?? .null)
            : ImageGenProvider(rawValue: raw)?.title ?? raw
        let model = meta["model"].string ?? ""
        return model.isEmpty ? provider : "\(provider) · \(model)"
    }

    /// A batch reports the prompts that failed, one line each after its first.
    private var failures: [String] {
        guard batch, let text = call.result else { return [] }
        return text.split(separator: "\n").map(String.init).compactMap { line in
            guard let range = line.range(of: " — failed: ") else { return nil }
            let reason = ImageGenFailure(message: String(line[range.upperBound...])).guidance
            return String(localized: "「\(String(line[..<range.lowerBound]))」没有生成：\(reason)")
        }
    }

    private func tiles<Tile: View>(count: Int, @ViewBuilder tile: @escaping (Int) -> Tile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(stride(from: 0, to: count, by: 2)), id: \.self) { start in
                HStack(spacing: 6) {
                    ForEach(start..<min(start + 2, count), id: \.self) { index in
                        tile(index)
                            .frame(width: Self.tile.width, height: Self.tile.height)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
            }
        }
    }

    // MARK: Failed

    private func failure(_ message: String) -> some View {
        let reason = ImageGenFailure(message: message)
        return VStack(alignment: .leading, spacing: 10) {
            Label(call.displayName == "edit_image" ? "图片没有编辑成功" : "图片没有生成成功", systemImage: "exclamationmark.triangle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.ink)
            Text(verbatim: reason.guidance)
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if reason.offersSettings {
                Button("生图设置") { app.requestCredentials(.imageGen) }
                    .buttonStyle(.capsule(.outline, height: 36, fill: false))
            }
        }
        .padding(14)
        .frame(maxWidth: 320, alignment: .leading)
        .background(Palette.field, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private extension ImageGenFailure {
    var guidance: String {
        switch self {
        case .phone: String(localized: "当前生图服务要求先绑定手机号。")
        case .signedOut: String(localized: "Fish Pocket 的登录已失效，请重新登录。")
        case .moderation: String(localized: "描述或图片未通过生图服务的内容审核。")
        case .balance: String(localized: "生图服务提示余额或额度已用完。")
        case .noKey: String(localized: "现在选的生图服务还没有填 API Key 或登录。")
        case .key: String(localized: "生图服务未接受当前密钥，请检查密钥和生图权限。")
        case .setup: String(localized: "生图配置不完整，请检查服务地址、模型和工作流。")
        case .model: String(localized: "当前生图模型不可用，请检查模型名称和权限。")
        case .stopped: String(localized: "生图已停止。")
        case .timeout: String(localized: "生图等待超时，请先确认服务端是否已完成。")
        case .network: String(localized: "无法连接生图服务，请检查网络和服务地址。")
        case .input, .request: String(localized: "请检查描述、参考图和所选尺寸是否符合模型要求。")
        case .busy, .server: String(localized: "生图服务暂时繁忙，请稍后再试。")
        case .other: String(localized: "请打开调用详情查看失败原因。")
        }
    }

    var offersSettings: Bool {
        switch self {
        case .phone, .signedOut, .balance, .noKey, .key, .setup, .model, .network: true
        default: false
        }
    }
}
