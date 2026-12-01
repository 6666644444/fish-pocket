import SwiftUI

extension EngineClient {
    /// The host plugin's own settings routes. SwiftUI and the Web UI share one configuration.
    func chatPluginRequest(
        _ path: String, query: [URLQueryItem] = [], body: JSON? = nil
    ) async throws -> JSON {
        var components = URLComponents(url: origin.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw URLError(.badURL) }
        var request = self.request(url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSON.parse(data)
        guard (200..<300).contains(status), let json, json["ok"].bool == true else {
            throw EngineError(code: "HTTP_\(status)",
                              message: json?["error"].string ?? String(localized: "插件请求失败（HTTP \(status)）"),
                              detail: json ?? .null)
        }
        return json
    }
}

/// An explicit save keeps sliders and partly typed text from writing the plugin's config on each edit.
@Observable @MainActor
final class ChatPluginSettingsDraft {
    private(set) var original: [String: JSON] = [:]
    var values: [String: JSON] = [:]
    var ready = false
    var busy = false
    var error: String?

    var changes: [String: JSON] { values.filter { original[$0.key] != $0.value } }

    func replace(with config: JSON) {
        original = config.object
        values = original
        ready = true
    }

    func updateUnedited(_ key: String, value: JSON) {
        if values[key] == original[key] { values[key] = value }
        original[key] = value
    }

    func string(_ key: String, default fallback: String = "") -> Binding<String> {
        Binding(get: { self.values[key]?.string ?? fallback }, set: { self.values[key] = .string($0) })
    }

    func flag(_ key: String, default fallback: Bool = false) -> Binding<Bool> {
        Binding(get: { self.values[key]?.bool ?? fallback }, set: { self.values[key] = .bool($0) })
    }

    func number(_ key: String, default fallback: Int) -> Binding<Int> {
        Binding(get: { self.values[key]?.int ?? fallback }, set: { self.values[key] = .number(Double($0)) })
    }

    func perform(_ operation: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await operation() } catch is CancellationError {} catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func save(using client: EngineClient, to path: String, configKey: String? = nil) async {
        let patch = changes
        guard !patch.isEmpty else { return }
        await perform {
            let response = try await client.chatPluginRequest(path, body: .object(patch))
            if let configKey { replace(with: response[configKey]) }
            else { replace(with: .object(original.merging(response.object) { _, new in new })) }
        }
    }
}

struct ChatPluginSettingStatus: View {
    let draft: ChatPluginSettingsDraft
    let retry: () async -> Void

    var body: some View {
        if let error = draft.error {
            Section {
                Text(verbatim: error).foregroundStyle(Palette.removed)
                if !draft.ready { Button("重试") { Task { await retry() } } }
            }
            .groupedRow()
        } else if draft.busy {
            Section { ProgressView() }.groupedRow()
        }
    }
}
