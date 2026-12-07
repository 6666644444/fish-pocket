import Compression
import CryptoKit
import Foundation
import PDFKit
import UIKit
import Vision

// The knowledge base (milestone 3 + DeepTutor parity): engine/plugins/learning (kb.*).
// The engine chunks, stores and searches; Apple's sentence vectors are made inside the engine
// (native/ios-native `nlp.vectors`). This file adds what only the app can do: read a PDF's
// text layer with PDFKit, fall back to offline VisionKit OCR for scanned PDFs, extract
// Word `.docx` text natively via ZIP/XML, decode text files, and call an OpenAI-compatible
// embedding provider whose key stays in the Keychain and never reaches the engine.

struct KnowledgeCollection: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var name: String
    var description: String
    var documentCount: Int
    let createdAt: Double
    var updatedAt: Double
}

struct KnowledgeDocument: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let title: String
    /// "txt", "md", "pdf", "docx" or "ocr".
    let kind: String
    let sourceName: String
    let chars: Int
    let chunkCount: Int
    /// BCP-47 code the engine detected for Apple's embedding; "" until then.
    let language: String
    /// "", "ok", "unavailable" (no Apple sentence embedding for the language), "failed".
    let embeddingStatus: String
    var collectionId: Int? = nil
    let createdAt: Double
    let updatedAt: Double
    var parser: String? = nil
    var hasPDF: Bool? = nil
    var sourceRevision: String? = nil
}

struct KnowledgePDFSection: Sendable {
    let pageStart: Int
    let pageEnd: Int
    let text: String
}

/// One search hit with its citation: document, chunk position, quoted text.
struct KnowledgeHit: Codable, Identifiable, Hashable, Sendable {
    let documentId: Int
    let documentTitle: String
    let chunkId: Int
    let ordinal: Int
    let chunkCount: Int
    let start: Int
    let end: Int
    let heading: String?
    let excerpt: String
    /// 《title》第 n/N 段（heading）
    let label: String
    let score: Double
    var pageStart: Int? = nil
    var pageEnd: Int? = nil
    var sourceRevision: String? = nil

    var id: Int { chunkId }
}

struct KnowledgeSearchResult: Codable, Sendable {
    /// "fts", "like", "hybrid" (keyword + vectors) or "none".
    let mode: String
    let results: [KnowledgeHit]
}

struct KnowledgeVectorModel: Codable, Hashable, Sendable {
    let model: String
    let dims: Int
    let chunks: Int
}

struct KnowledgeStatus: Codable, Sendable {
    struct Vectors: Codable, Sendable { let chunks: Int; let models: [KnowledgeVectorModel] }
    struct Apple: Codable, Sendable { let available: Bool; let enabled: Bool }
    let search: String
    let vectors: Vectors
    let appleEmbedding: Apple
}

struct KnowledgePending: Codable, Sendable { let chunkId: Int; let text: String; let sourceRevision: String }
struct KnowledgeStored: Codable, Sendable { let stored: Int; let dims: Int? }

extension LearningClient {
    func knowledgeStatus() async throws -> KnowledgeStatus { try await call("kb.status") }
    func knowledgeCollections() async throws -> [KnowledgeCollection] { try await call("kb.collections.list") }
    func createKnowledgeCollection(name: String, description: String = "") async throws -> KnowledgeCollection {
        try await call("kb.collections.create", ["name": .string(name), "description": .string(description)])
    }
    func deleteKnowledgeCollection(_ id: Int) async throws {
        _ = try await call("kb.collections.delete", ["id": .number(Double(id))], as: LearningDeleted.self)
    }
    func documents() async throws -> [KnowledgeDocument] { try await call("kb.documents.list") }
    func importDocument(title: String, kind: String, text: String, sourceName: String, collectionId: Int? = nil, markdown: Bool = false) async throws -> KnowledgeDocument {
        var params: [String: JSON] = [
            "title": .string(title), "kind": .string(kind), "text": .string(text), "sourceName": .string(sourceName),
        ]
        if let collectionId { params["collectionId"] = .number(Double(collectionId)) }
        if markdown { params["markdown"] = .bool(true) }
        return try await call("kb.documents.import", params)
    }
    func importPDF(title: String, kind: String, sections: [KnowledgePDFSection], sourceName: String, collectionId: Int?, parser: String, sourceToken: String?) async throws -> KnowledgeDocument {
        var params: [String: JSON] = [
            "title": .string(title), "kind": .string(kind), "sourceName": .string(sourceName),
            "markdown": .bool(parser != "local"), "parser": .string(parser),
            "sections": .array(sections.map { .object([
                "pageStart": .number(Double($0.pageStart)), "pageEnd": .number(Double($0.pageEnd)), "text": .string($0.text),
            ]) }),
        ]
        if let collectionId { params["collectionId"] = .number(Double(collectionId)) }
        if let sourceToken { params["sourceToken"] = .string(sourceToken) }
        return try await call("kb.documents.import", params, timeout: 110)
    }

    func documentPDF(_ id: Int, sourceRevision: String?) async throws -> Data {
        let route = engine.origin.appendingPathComponent(LearningAPI.path("kb.documents.source"))
        var request = engine.request(route)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        var params: [String: JSON] = ["id": .number(Double(id))]
        if let sourceRevision { params["sourceRevision"] = .string(sourceRevision) }
        request.httpBody = try LearningAPI.body(params)
        request.timeoutInterval = 110
        let (data, response) = try await engine.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            _ = try LearningAPI.decode(LearningDeleted.self, data: data, status: status)
            throw KnowledgeImportError.unreadablePDF
        }
        return data
    }

    func deleteDocument(_ id: Int) async throws {
        _ = try await call("kb.documents.delete", ["id": .number(Double(id))], as: LearningDeleted.self)
    }
    /// `queryVectors`: vectors the app made itself (an OpenAI-compatible provider), by model.
    func searchKnowledge(_ query: String, queryVectors: [(model: String, vector: [Float])] = [], collectionId: Int? = nil, limit: Int = 10) async throws -> KnowledgeSearchResult {
        var params: [String: JSON] = ["query": .string(query), "limit": .number(Double(limit))]
        if let collectionId { params["collectionId"] = .number(Double(collectionId)) }
        if !queryVectors.isEmpty {
            params["queryVectors"] = .array(queryVectors.map { entry in
                .object(["model": .string(entry.model), "vector": .array(entry.vector.map { .number(Double($0)) })])
            })
        }
        return try await call("kb.search", params)
    }
    func pendingVectors(model: String, limit: Int = 32, document: KnowledgeDocument? = nil) async throws -> [KnowledgePending] {
        var params: [String: JSON] = ["model": .string(model), "limit": .number(Double(limit))]
        if let document {
            guard let revision = document.sourceRevision else { return [] }
            params["documentId"] = .number(Double(document.id))
            params["sourceRevision"] = .string(revision)
        }
        return try await call("kb.vectors.pending", params)
    }
    func putVectors(model: String, items: [(source: KnowledgePending, vector: [Float])]) async throws -> KnowledgeStored {
        try await call("kb.vectors.put", [
            "model": .string(model),
            "items": .array(items.map { item in
                .object([
                    "chunkId": .number(Double(item.source.chunkId)),
                    "sourceRevision": .string(item.source.sourceRevision),
                    "vector": .array(item.vector.map { .number(Double($0)) }),
                ])
            }),
        ])
    }
    func setAppleEmbedding(_ on: Bool) async throws -> LearningSettings {
        try await call("settings.update", ["appleEmbedding": .bool(on)])
    }
}

// MARK: - Reading files

enum KnowledgeImportError: LocalizedError, Equatable {
    case unsupportedType(String)
    case unreadableText
    case tooLong(Int)
    case scannedPDF
    case unreadablePDF
    case unreadableDocx

    var errorDescription: String? {
        switch self {
        case .unsupportedType(let ext): String(localized: "暂不支持导入 .\(ext) 文件，请选择 txt、Markdown、DOCX 或 PDF")
        case .unreadableText: String(localized: "无法识别这个文件的文字编码")
        case .tooLong(let count): String(localized: "文件太长（\(count) 字），一次最多导入 200 万字")
        case .scannedPDF: String(localized: "这个 PDF 没有文字层，且离线 OCR 未识别出文字")
        case .unreadablePDF: String(localized: "无法打开这个 PDF")
        case .unreadableDocx: String(localized: "无法解析这个 Word（.docx）文档")
        }
    }
}

enum KnowledgeFiles {
    /// What one import may hold, in characters; the engine allows more, but one request is
    /// a single JSON body and this keeps it modest.
    static let maxCharacters = 2_000_000
    private static let maxDocumentXMLBytes = 32 * 1024 * 1024

    /// "txt", "md", "docx" or "pdf" for a file name, or nil.
    static func kind(of fileName: String) -> String? {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "txt", "text": "txt"
        case "md", "markdown": "md"
        case "docx": "docx"
        case "pdf": "pdf"
        default: nil
        }
    }

    /// UTF-8 (with or without BOM), UTF-16 with BOM, then GB 18030 (most Chinese text files
    /// that are not UTF-8).
    static func decodeText(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        if let text = String(data: data, encoding: .utf8) {
            return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        }
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: gb)
    }

    /// Keep native text and OCR only the pages with no text layer, in their original order.
    static func extractPDF(_ document: PDFDocument, forceOCR: Bool = false, recognize: ((PDFPage) -> String?)? = nil) throws
        -> (text: String, usedOCR: Bool, emptyPages: [Int], sections: [KnowledgePDFSection]) {
        let recognize = recognize ?? recognizePage
        var texts: [String] = []
        var sections: [KnowledgePDFSection] = []
        var skipped: [Int] = []
        var usedOCR = false
        var characters = 0
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else {
                skipped.append(index + 1)
                continue
            }
            let layer = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ocr = layer.isEmpty || forceOCR
                ? (recognize(page)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : ""
            let pageText = ocr.isEmpty ? layer : ocr
            guard !pageText.isEmpty else {
                skipped.append(index + 1)
                continue
            }
            if !ocr.isEmpty { usedOCR = true }
            characters += pageText.unicodeScalars.count + (texts.isEmpty ? 0 : 2)
            if characters > maxCharacters { throw KnowledgeImportError.tooLong(characters) }
            texts.append(pageText)
            sections.append(KnowledgePDFSection(pageStart: index + 1, pageEnd: index + 1, text: pageText))
        }
        return (texts.joined(separator: "\n\n"), usedOCR, skipped, sections)
    }

    private static func recognizePage(_ page: PDFPage) -> String? {
        autoreleasepool {
            let box = page.bounds(for: .mediaBox)
            guard box.width > 0, box.height > 0 else { return nil }
            let scale = min(2.0, 2048.0 / max(box.width, box.height))
            let size = CGSize(width: max(1, (box.width * scale).rounded()), height: max(1, (box.height * scale).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            let image = renderer.image { ctx in
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                ctx.cgContext.translateBy(x: 0, y: size.height)
                ctx.cgContext.scaleBy(x: scale, y: -scale)
                ctx.cgContext.translateBy(x: -box.origin.x, y: -box.origin.y)
                page.draw(with: .mediaBox, to: ctx.cgContext)
            }
            guard let cgImage = image.cgImage else { return nil }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                return (request.results ?? [])
                    .compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
            } catch {
                return nil
            }
        }
    }

    /// Pure-Swift `.docx` text extractor: reads `word/document.xml` from the ZIP archive and
    /// collects paragraphs (`<w:p>`), text runs (`<w:t>`), tabs and line breaks.
    static func extractDocxText(_ data: Data) -> String? {
        guard let xmlData = extractZipEntry(data, named: "word/document.xml") else { return nil }
        let parser = DocxXMLCollector()
        let xml = XMLParser(data: xmlData)
        xml.delegate = parser
        guard xml.parse() else { return nil }
        let text = parser.result.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Extracts one entry from a ZIP file (supports Store method 0 and Deflate method 8).
    static func extractZipEntry(_ data: Data, named targetName: String) -> Data? {
        let bytes = [UInt8](data)
        let n = bytes.count
        guard n >= 22 else { return nil }

        func u16(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8) | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
        }

        // Locate End of Central Directory record (signature 0x06054b50) from the tail.
        let minEocd = max(0, n - 65_557)
        var eocdOffset: Int?
        var pos = n - 22
        while pos >= minEocd {
            if bytes[pos] == 0x50, bytes[pos + 1] == 0x4B, bytes[pos + 2] == 0x05, bytes[pos + 3] == 0x06 {
                eocdOffset = pos
                break
            }
            pos -= 1
        }
        guard let eocd = eocdOffset else { return nil }
        let cdCount = u16(eocd + 10)
        let cdOffset = u32(eocd + 16)
        guard cdOffset >= 0, cdOffset < n else { return nil }

        var cursor = cdOffset
        for _ in 0..<cdCount {
            guard cursor + 46 <= n,
                  bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B,
                  bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02 else { break }
            let method = u16(cursor + 10)
            let compSize = u32(cursor + 20)
            let uncompSize = u32(cursor + 24)
            let nameLen = u16(cursor + 28)
            let extraLen = u16(cursor + 30)
            let commentLen = u16(cursor + 32)
            let localOffset = u32(cursor + 42)
            guard cursor + 46 + nameLen <= n else { break }
            let entryName = String(bytes: bytes[(cursor + 46)..<(cursor + 46 + nameLen)], encoding: .utf8) ?? ""
            cursor += 46 + nameLen + extraLen + commentLen
            guard entryName == targetName else { continue }
            guard uncompSize <= maxDocumentXMLBytes, compSize <= maxDocumentXMLBytes else { return nil }
            guard localOffset + 30 <= n,
                  bytes[localOffset] == 0x50, bytes[localOffset + 1] == 0x4B,
                  bytes[localOffset + 2] == 0x03, bytes[localOffset + 3] == 0x04 else { return nil }
            let lhNameLen = u16(localOffset + 26)
            let lhExtraLen = u16(localOffset + 28)
            let dataStart = localOffset + 30 + lhNameLen + lhExtraLen
            let dataEnd = dataStart + compSize
            guard dataStart >= 0, dataEnd <= n, compSize >= 0 else { return nil }
            let slice = Data(bytes[dataStart..<dataEnd])
            if method == 0 { return compSize == uncompSize ? slice : nil }
            if method == 8 { return inflateRawDeflate(slice, expectedSize: uncompSize) }
            return nil
        }
        return nil
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) -> Data? {
        guard !compressed.isEmpty else { return Data() }
        guard expectedSize > 0, expectedSize <= maxDocumentXMLBytes else { return nil }
        // Leave one sentinel byte so a decoder that fills the buffer cannot
        // be mistaken for a file with exactly the declared uncompressed size.
        let cap = expectedSize + 1
        var dst = Data(count: cap)
        let decoded = compressed.withUnsafeBytes { srcPtr -> Int in
            guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBytes { dstPtr -> Int in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dstBase, cap, srcBase, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == expectedSize else { return nil }
        dst.count = decoded
        return dst
    }

    /// Title, kind and text of a file the user picked. Throws a message the screen can show.
    static func read(_ url: URL) throws -> (title: String, kind: String, text: String, emptyPages: [Int]) {
        let name = url.lastPathComponent
        guard var kind = kind(of: name) else { throw KnowledgeImportError.unsupportedType(url.pathExtension) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let text: String
        var emptyPages: [Int] = []
        if kind == "pdf" {
            guard let document = PDFDocument(url: url) else { throw KnowledgeImportError.unreadablePDF }
            let extracted = try extractPDF(document)
            guard !extracted.text.isEmpty else { throw KnowledgeImportError.scannedPDF }
            if extracted.usedOCR { kind = "ocr" }
            text = extracted.text
            emptyPages = extracted.emptyPages
        } else if kind == "docx" {
            guard let data = try? Data(contentsOf: url), let extracted = extractDocxText(data) else {
                throw KnowledgeImportError.unreadableDocx
            }
            text = extracted
        } else {
            guard let data = try? Data(contentsOf: url), let decoded = decodeText(data) else { throw KnowledgeImportError.unreadableText }
            text = decoded
        }
        let count = text.unicodeScalars.count
        if count > maxCharacters { throw KnowledgeImportError.tooLong(count) }
        return ((name as NSString).deletingPathExtension, kind, text, emptyPages)
    }
}

private final class DocxXMLCollector: NSObject, XMLParserDelegate {
    private var paragraphs: [String] = []
    private var current = ""
    private var inText = false

    var result: String { paragraphs.joined(separator: "\n") }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if local == "p" {
            current = ""
        } else if local == "t" {
            inText = true
        } else if local == "tab" {
            current.append("\t")
        } else if local == "br" || local == "cr" {
            current.append("\n")
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { current.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if local == "t" {
            inText = false
        } else if local == "p" {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { paragraphs.append(trimmed) }
            current = ""
        }
    }
}

// MARK: - OpenAI-compatible embedding provider

/// An OpenAI-compatible `/embeddings` endpoint. Base URL and model in UserDefaults; the key
/// in the Keychain, on this device only. Optional: Apple's embedding is the default.
struct EmbeddingProvider: Equatable, Sendable {
    var baseURL: String
    var model: String

    private static let baseKey = "learning.embedding.baseURL"
    private static let modelKey = "learning.embedding.model"
    private static let configurationLock = NSLock()
    static let keyAccount = "learning.embedding.apiKey"

    /// The configured provider, or nil when none is set up.
    static var current: EmbeddingProvider? {
        configurationLock.withLock { readConfiguration() }
    }

    private static func readConfiguration() -> EmbeddingProvider? {
        let defaults = UserDefaults.standard
        guard let base = defaults.string(forKey: baseKey), !base.isEmpty,
              let model = defaults.string(forKey: modelKey), !model.isEmpty else { return nil }
        return EmbeddingProvider(baseURL: base, model: model)
    }

    @discardableResult
    static func save(_ provider: EmbeddingProvider?, key: String? = nil) -> Bool {
        configurationLock.withLock {
            if provider == nil || readConfiguration()?.endpoint != provider?.endpoint {
                LearningKeychain.write(keyAccount, nil)
            }
            let defaults = UserDefaults.standard
            defaults.set(provider?.baseURL, forKey: baseKey)
            defaults.set(provider?.model, forKey: modelKey)
            if provider != nil, let key, !key.isEmpty { LearningKeychain.write(keyAccount, key) }
            return LearningKeychain.read(keyAccount)?.isEmpty == false
        }
    }

    /// The v2 key isolates endpoints even if they use the same host and model name.
    /// Legacy vectors remain on disk; their original endpoint cannot be recovered from the old key.
    var engineModel: String {
        let location = endpoint?.absoluteString ?? baseURL
        let parts = Data("\(location.utf8.count):\(location)\(model)".utf8)
        let digest = SHA256.hash(data: parts).map { String(format: "%02x", $0) }.joined()
        return "openai/v2/\(digest)"
    }

    var endpoint: URL? {
        guard let parts = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              var url = parts.url else { return nil }
        if !url.path.hasSuffix("/embeddings") { url.appendPathComponent("embeddings") }
        return url
    }

    static func requestBody(model: String, texts: [String]) throws -> Data {
        try JSONEncoder().encode(JSON.object(["model": .string(model), "input": .array(texts.map { .string($0) })]))
    }

    /// The vectors in an `/embeddings` reply, in input order (`data[].index`).
    static func parse(_ data: Data, count: Int) throws -> [[Float]] {
        let reply = try JSON.parse(data)
        if let message = reply["error"]["message"].string { throw LearningError(kind: "transport", message: message, status: 0) }
        let invalid = LearningError(kind: "transport", message: String(localized: "向量服务的返回内容不完整"), status: 0)
        let rows = reply["data"].array
        guard rows.count == count else { throw invalid }
        var out = [[Float]?](repeating: nil, count: count)
        var dimensions: Int?
        for (position, item) in rows.enumerated() {
            let index: Int
            if let supplied = item["index"].double {
                guard let exact = Int(exactly: supplied) else { throw invalid }
                index = exact
            } else {
                guard item["index"] == .null else { throw invalid }
                index = position
            }
            guard index >= 0, index < count, out[index] == nil else { throw invalid }
            let values = item["embedding"].array
            guard (1...4096).contains(values.count), dimensions == nil || dimensions == values.count else { throw invalid }
            let vector = try values.map { value -> Float in
                guard let number = value.double else { throw invalid }
                let float = Float(number)
                guard float.isFinite else { throw invalid }
                return float
            }
            dimensions = vector.count
            out[index] = vector
        }
        return out.compactMap { $0 }
    }

    func embed(_ texts: [String]) async throws -> [[Float]] {
        guard let endpoint else { throw LearningError(kind: "invalid", message: String(localized: "向量服务的地址必须以 https:// 开头"), status: 0) }
        let savedKey = try Self.configurationLock.withLock {
            guard Self.readConfiguration() == self else { throw CancellationError() }
            return LearningKeychain.read(Self.keyAccount)
        }
        guard let key = savedKey, !key.isEmpty else {
            throw LearningError(kind: "invalid", message: String(localized: "还没有填写向量服务的 API Key"), status: 0)
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
        request.httpBody = try Self.requestBody(model: model, texts: texts)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard Self.current == self else { throw CancellationError() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let message = (try? JSON.parse(data))?["error"]["message"].string ?? String(localized: "向量服务请求失败（HTTP \(status)）")
            throw LearningError(kind: "transport", message: message, status: status)
        }
        return try Self.parse(data, count: texts.count)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Embed every chunk that lacks this provider's vector, in batches.
    @discardableResult
    func indexPending(_ client: LearningClient, batch: Int = 32, document: KnowledgeDocument? = nil) async throws -> Int {
        let vectorModel = engineModel
        var stored = 0
        while !Task.isCancelled {
            let pending = try await client.pendingVectors(model: vectorModel, limit: batch, document: document)
            if pending.isEmpty { break }
            let vectors = try await embed(pending.map(\.text))
            try Task.checkCancellation()
            stored += try await client.putVectors(model: vectorModel, items: zip(pending, vectors).map { (source: $0, vector: $1) }).stored
        }
        return stored
    }
}

/// The learning features' secrets, kept in the Keychain on this device only.
enum LearningKeychain {
    private static var service: String { (Bundle.main.bundleIdentifier ?? "dsh-ios") + ".learning" }

    static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Create without deleting an existing item, including one temporarily locked.
    static func add(_ account: String, _ value: String) {
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(attributes as CFDictionary, nil)
    }

    /// Store a value; nil removes it.
    static func write(_ account: String, _ value: String?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var attributes = query
        attributes[kSecValueData as String] = Data(value.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }
}
