import Foundation
import PDFKit

/// Cloud formula recognition, called only from the explicit MinerU import action.
enum MinerUPDF {
    private static let api = URL(string: "https://mineru.net/api/v1/agent/parse")!
    private static let uploadHosts: Set<String> = ["oss-mineru.openxlab.org.cn", "mineru.oss-cn-shanghai.aliyuncs.com"]
    private static let resultHosts: Set<String> = ["cdn-mineru.openxlab.org.cn"]
    private static let maxBytes = 10 * 1024 * 1024
    private static let maxPages = 20

    enum Failure: Error, Equatable {
        case fileLimit
        case service
    }

    private struct Reply: Decodable {
        let code: Int
        let data: Status?
    }

    private struct Status: Decodable {
        let task_id: String?
        let file_url: String?
        let state: String?
        let markdown_url: String?
    }

    private final class BlockRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size > 0, size <= maxBytes else { throw Failure.fileLimit }
        let data = try Data(contentsOf: url)
        guard data.count <= maxBytes else { throw Failure.fileLimit }
        guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount > 0 else {
            throw KnowledgeImportError.unreadablePDF
        }
        guard pdf.pageCount <= maxPages else { throw Failure.fileLimit }
        return data
    }

    static func markdown(from pdf: Data) async throws -> String {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        let session = URLSession(configuration: configuration, delegate: BlockRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await markdown(from: pdf, session: session)
    }

    static func markdown(from pdf: Data, session: URLSession, pollInterval: Duration = .seconds(3)) async throws -> String {
        guard !pdf.isEmpty, pdf.count <= maxBytes else { throw Failure.fileLimit }
        var submit = URLRequest(url: api.appendingPathComponent("file"))
        submit.httpMethod = "POST"
        submit.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The service needs the file type. The user's filename stays on device.
        submit.httpBody = try JSONSerialization.data(withJSONObject: [
            "file_name": "document.pdf", "language": "ch",
            "is_ocr": true, "enable_formula": true, "enable_table": true,
        ])
        let created = try await status(for: submit, session: session)
        guard let taskId = created.task_id, taskId.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil,
              let uploadURL = serviceURL(created.file_url, hosts: uploadHosts) else { throw Failure.service }
        var upload = URLRequest(url: uploadURL)
        upload.httpMethod = "PUT"
        upload.httpBody = pdf
        _ = try await checkedData(for: upload, session: session)

        let request = URLRequest(url: api.appendingPathComponent(taskId))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(120))
        while clock.now < deadline {
            let result = try await status(for: request, session: session)
            switch result.state {
            case "done":
                guard let resultURL = serviceURL(result.markdown_url, hosts: resultHosts) else { throw Failure.service }
                let data = try await checkedData(for: URLRequest(url: resultURL), session: session)
                guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { throw Failure.service }
                let count = text.unicodeScalars.count
                guard count <= KnowledgeFiles.maxCharacters else { throw KnowledgeImportError.tooLong(count) }
                return text
            case "waiting-file", "uploading", "pending", "running":
                try await Task.sleep(for: pollInterval)
            default:
                throw Failure.service
            }
        }
        throw Failure.service
    }

    private static func serviceURL(_ raw: String?, hosts: Set<String>) -> URL? {
        guard let raw, let url = URL(string: raw), url.scheme == "https",
              let host = url.host, hosts.contains(host), url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return nil }
        return url
    }

    private static func status(for request: URLRequest, session: URLSession) async throws -> Status {
        let reply = try JSONDecoder().decode(Reply.self, from: await checkedData(for: request, session: session))
        guard reply.code == 0, let data = reply.data else { throw Failure.service }
        return data
    }

    private static func checkedData(for request: URLRequest, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw Failure.service }
        return data
    }
}
