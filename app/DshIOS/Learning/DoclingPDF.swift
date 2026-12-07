import Foundation

enum DoclingPDF {
    private static let addressKey = "learning.docling.address"
    private static let secretKey = "learning.docling.apiKey"
    private static let configurationLock = NSLock()
    private static let pageBreak = "<!-- firefly-docling-page-break -->"
    static let officeExtensions = ["docx", "pptx", "xlsx", "csv", "html", "htm"]

    static var address: String { UserDefaults.standard.string(forKey: addressKey) ?? "" }
    static var hasKey: Bool { LearningKeychain.read(secretKey) != nil }

    static func endpoint(_ address: String) -> URL? {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        return parts.url?.appendingPathComponent("v1/convert/file")
    }

    static func save(address: String, key: String, clearKey: Bool) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        configurationLock.withLock {
            if self.address != trimmed || clearKey { LearningKeychain.write(secretKey, nil) }
            UserDefaults.standard.set(trimmed, forKey: addressKey)
            if !clearKey && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                LearningKeychain.write(secretKey, key.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

    static func sections(_ pdf: Data, endpoint: URL, start: Int, count: Int) async throws -> [KnowledgePDFSection] {
        let text = try await markdown(pdf, ext: "pdf", endpoint: endpoint)
        return splitPages(text, start: start, count: count)
    }

    static func splitPages(_ text: String, start: Int, count: Int) -> [KnowledgePDFSection] {
        var pages = text.components(separatedBy: pageBreak)
        if pages.count == count + 1, pages.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            pages.removeLast()
        }
        guard pages.count == count else {
            return [.init(pageStart: start, pageEnd: start + count - 1, text: text)]
        }
        return pages.enumerated().compactMap { offset, raw in
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return .init(pageStart: start + offset, pageEnd: start + offset, text: text)
        }
    }

    static func office(_ url: URL, endpoint: URL) async throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.lowercased()
        guard officeExtensions.contains(ext),
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 24 * 1024 * 1024 else {
            throw KnowledgeImportError.unsupportedType(ext)
        }
        return try await markdown(Data(contentsOf: url), ext: ext, endpoint: endpoint)
    }

    private static func markdown(_ data: Data, ext: String, endpoint: URL) async throws -> String {
        let key = try configurationLock.withLock {
            guard endpoint == Self.endpoint(address) else { throw Failure.destinationChanged }
            return LearningKeychain.read(secretKey)
        }
        let options = ext == "pdf" ? [
            "from_formats": "pdf", "to_formats": "md", "do_ocr": "true",
            "do_table_structure": "true", "do_formula_enrichment": "true",
            "image_export_mode": "placeholder", "md_page_break_placeholder": pageBreak,
        ] : ["to_formats": "md", "image_export_mode": "placeholder"]
        let boundary = UUID().uuidString
        var body = Data()
        for (field, value) in options.sorted(by: { $0.key < $1.key }) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\r\n\r\n\(value)\r\n".utf8))
        }
        let type = ext == "pdf" ? "application/pdf" : "application/octet-stream"
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"files\"; filename=\"document.\(ext)\"\r\nContent-Type: \(type)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 190
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "X-Api-Key")
        try Task.checkCancellation()
        let (reply, response) = try await session.upload(for: request, from: body)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let result = try? JSONDecoder().decode(Reply.self, from: reply),
              result.status == nil || result.status == "success",
              let input = result.document?.md_content else { throw Failure.service }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.service }
        let count = text.unicodeScalars.count
        guard count <= KnowledgeFiles.maxCharacters else { throw KnowledgeImportError.tooLong(count) }
        return text
    }

    private struct Reply: Decodable {
        struct Document: Decodable { let md_content: String? }
        let document: Document?
        let status: String?
    }

    enum Failure: LocalizedError, Equatable {
        case destinationChanged, service
        var errorDescription: String? { String(localized: "Docling 未能解析这份文件，请检查服务地址和 API 密钥。") }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
