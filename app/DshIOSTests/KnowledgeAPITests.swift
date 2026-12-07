import NaturalLanguage
import PDFKit
import UIKit
import XCTest
@testable import DshIOS

/// The knowledge base's app side (Learning/KnowledgeAPI.swift): reply shapes, file reading,
/// PDF text extraction, the OpenAI-compatible provider's wire format, and an evaluation of
/// Apple's sentence embedding on this simulator. No engine runs here.
final class KnowledgeAPITests: XCTestCase {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    func testDecodesDocumentsAndSearchHits() throws {
        let docs = #"{"ok":true,"result":[{"id":1,"title":"微积分","kind":"md","sourceName":"a.md","chars":900,"chunkCount":3,"language":"zh-Hans","embeddingStatus":"ok","createdAt":1,"updatedAt":2}]}"#
        let documents = try LearningAPI.decode([KnowledgeDocument].self, data: data(docs), status: 200)
        XCTAssertEqual(documents.first?.language, "zh-Hans")
        let hits = #"{"ok":true,"result":{"mode":"hybrid","results":[{"documentId":1,"documentTitle":"微积分","chunkId":7,"ordinal":1,"chunkCount":3,"start":10,"end":90,"heading":"导数","excerpt":"导数是…","label":"《微积分》第 2/3 段（导数）","score":0.03},{"documentId":1,"documentTitle":"微积分","chunkId":8,"ordinal":2,"chunkCount":3,"start":80,"end":120,"excerpt":"x","label":"《微积分》第 3/3 段","score":0.01}]}}"#
        let found = try LearningAPI.decode(KnowledgeSearchResult.self, data: data(hits), status: 200)
        XCTAssertEqual(found.mode, "hybrid")
        XCTAssertEqual(found.results.map(\.chunkId), [7, 8])
        XCTAssertEqual(found.results[0].heading, "导数")
        XCTAssertNil(found.results[1].heading)
    }

    func testScannedPDFRefusalKeepsItsKind() {
        let reply = #"{"error":{"kind":"unsupported","message":"this PDF has no text layer"}}"#
        XCTAssertThrowsError(try LearningAPI.decode(KnowledgeDocument.self, data: data(reply), status: 422)) { error in
            XCTAssertEqual((error as? LearningError)?.kind, "unsupported")
        }
    }

    func testFileKinds() {
        XCTAssertEqual(KnowledgeFiles.kind(of: "a.TXT"), "txt")
        XCTAssertEqual(KnowledgeFiles.kind(of: "notes.markdown"), "md")
        XCTAssertEqual(KnowledgeFiles.kind(of: "b.md"), "md")
        XCTAssertEqual(KnowledgeFiles.kind(of: "c.pdf"), "pdf")
        XCTAssertEqual(KnowledgeFiles.kind(of: "d.docx"), "docx")
        XCTAssertNil(KnowledgeFiles.kind(of: "e.exe"))
    }

    func testDoclingPreservesAbsolutePagesAndAvoidsGuessingWithoutPageMarkers() throws {
        let pages = DoclingPDF.splitPages("first\n<!-- firefly-docling-page-break -->\n$$x^2=4$$", start: 21, count: 2)
        XCTAssertEqual(pages.map(\.pageStart), [21, 22])
        XCTAssertEqual(pages.last?.text, "$$x^2=4$$")
        let unknown = DoclingPDF.splitPages("Pages without markers", start: 31, count: 3)
        XCTAssertEqual(unknown.count, 1)
        XCTAssertEqual(unknown.first?.pageStart, 31)
        XCTAssertEqual(unknown.first?.pageEnd, 33)
        XCTAssertEqual(DoclingPDF.endpoint("https://docling.example.test")?.path, "/v1/convert/file")
        XCTAssertNil(DoclingPDF.endpoint("https://user@docling.example.test"))
    }

    func testMinerUFollowsTheUploadAndPollingProtocol() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MinerUFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let markdown = try await MinerUPDF.markdown(from: data("%PDF-test"), session: session, pollInterval: .zero)
        XCTAssertEqual(markdown, "# Worksheet\n\n$$x^2 = 4$$")
    }

    func testDoclingRejectsAStaleUploadDestination() async throws {
        let first = try XCTUnwrap(DoclingPDF.endpoint("https://reviewed.invalid"))
        let other = try XCTUnwrap(DoclingPDF.endpoint("https://different.invalid"))
        let stale = first == DoclingPDF.endpoint(DoclingPDF.address) ? other : first
        do {
            _ = try await DoclingPDF.sections(data("synthetic document"), endpoint: stale, start: 1, count: 1)
            XCTFail("An unconfigured destination must not receive a document")
        } catch {
            XCTAssertEqual(error as? DoclingPDF.Failure, .destinationChanged)
        }
    }

    func testKnowledgePDFImportStopsWhenDoclingDestinationIsStale() async throws {
        let pdf = try makePDF(drawText: "Local fallback would succeed")
        defer { try? FileManager.default.removeItem(at: pdf) }
        let first = try XCTUnwrap(DoclingPDF.endpoint("https://reviewed.invalid"))
        let other = try XCTUnwrap(DoclingPDF.endpoint("https://different.invalid"))
        let stale = first == DoclingPDF.endpoint(DoclingPDF.address) ? other : first
        do {
            _ = try await KnowledgePDFImport.parse(pdf, token: nil, parser: .docling, docling: stale)
            XCTFail("A stale upload approval must not be converted into a local import")
        } catch {
            XCTAssertEqual(error as? DoclingPDF.Failure, .destinationChanged)
        }
    }

    func testMinerURejectsAnUnexpectedUploadHost() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MinerUBadUploadFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            _ = try await MinerUPDF.markdown(from: data("%PDF-test"), session: session, pollInterval: .zero)
            XCTFail("An unexpected upload endpoint must be rejected")
        } catch MinerUPDF.Failure.service {
            // The fixture does not permit any request to the unexpected host.
        }
    }

    func testMinerUOnlyReadsFilesWithinThePageLimit() throws {
        let short = try makePDF(drawText: "x^2")
        defer { try? FileManager.default.removeItem(at: short) }
        XCTAssertTrue(try MinerUPDF.read(short).starts(with: data("%PDF-")))

        let long = FileManager.default.temporaryDirectory.appendingPathComponent("kb-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: long) }
        try UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 100, height: 100)).writePDF(to: long) { context in
            for _ in 0..<21 { context.beginPage() }
        }
        XCTAssertThrowsError(try MinerUPDF.read(long)) { error in
            XCTAssertEqual(error as? MinerUPDF.Failure, .fileLimit)
        }
    }

    func testDecodesUTF8WithBOMUTF16AndGB18030() throws {
        XCTAssertEqual(KnowledgeFiles.decodeText(Data([0xEF, 0xBB, 0xBF]) + Data("你好".utf8)), "你好")
        XCTAssertEqual(KnowledgeFiles.decodeText("函数".data(using: .utf16)!), "函数")
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let bytes = try XCTUnwrap("导数是变化率".data(using: gb))
        XCTAssertNil(String(data: bytes, encoding: .utf8), "the sample really is not UTF-8")
        XCTAssertEqual(KnowledgeFiles.decodeText(bytes), "导数是变化率")
    }

    private func makePDF(drawText: String?) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kb-\(UUID().uuidString).pdf")
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 400, height: 400))
        try renderer.writePDF(to: url) { context in
            context.beginPage()
            if let drawText {
                (drawText as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: [.font: UIFont.systemFont(ofSize: 14)])
            } else {
                UIColor.gray.setFill()
                UIRectFill(CGRect(x: 20, y: 20, width: 200, height: 100))
            }
        }
        return url
    }

    func testReadsAPDFTextLayerAndRefusesAScan() throws {
        let text = try makePDF(drawText: "Derivatives measure change")
        let read = try KnowledgeFiles.read(text)
        XCTAssertEqual(read.kind, "pdf")
        XCTAssertTrue(read.text.contains("Derivatives measure change"), read.text)
        let scan = try makePDF(drawText: nil)
        XCTAssertThrowsError(try KnowledgeFiles.read(scan)) { error in
            XCTAssertEqual(error as? KnowledgeImportError, .scannedPDF)
        }
    }

    func testMixedPDFExtractsScansInOrderAfterPageForty() throws {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 400, height: 400))
        let data = renderer.pdfData { context in
            for index in 1...43 {
                context.beginPage()
                if index == 1 || index == 43 {
                    ("Text page \(index)" as NSString).draw(at: CGPoint(x: 20, y: 20))
                }
            }
        }
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        var recognized: [Int] = []
        let result = try KnowledgeFiles.extractPDF(pdf) { page in
            let number = pdf.index(for: page) + 1
            recognized.append(number)
            return number == 42 ? nil : "Scan page \(number)"
        }
        XCTAssertEqual(recognized, Array(2...42))
        XCTAssertTrue(result.usedOCR)
        XCTAssertEqual(result.emptyPages, [42])
        let pages = result.text.components(separatedBy: "\n\n")
        XCTAssertEqual(pages.first, "Text page 1")
        XCTAssertEqual(pages.suffix(2), ["Scan page 41", "Text page 43"])
    }

    func testRefusesOtherTypesAndOverlongFiles() throws {
        let exe = FileManager.default.temporaryDirectory.appendingPathComponent("x.exe")
        try Data("x".utf8).write(to: exe)
        XCTAssertThrowsError(try KnowledgeFiles.read(exe)) { error in
            XCTAssertEqual(error as? KnowledgeImportError, .unsupportedType("exe"))
        }
        let long = FileManager.default.temporaryDirectory.appendingPathComponent("long.txt")
        try Data(String(repeating: "长", count: KnowledgeFiles.maxCharacters + 1).utf8).write(to: long)
        XCTAssertThrowsError(try KnowledgeFiles.read(long)) { error in
            XCTAssertEqual(error as? KnowledgeImportError, .tooLong(KnowledgeFiles.maxCharacters + 1))
        }
    }

    func testExtractsDocxStoredZipText() throws {
        let xml = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:r><w:t>线性代数第一章</w:t></w:r></w:p>
            <w:p><w:r><w:t>特征值与特征向量</w:t></w:r></w:p>
          </w:body>
        </w:document>
        """.utf8)
        let zip = makeStoredZip(name: "word/document.xml", content: xml)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sample-\(UUID().uuidString).docx")
        try zip.write(to: url)
        let read = try KnowledgeFiles.read(url)
        XCTAssertEqual(read.kind, "docx")
        XCTAssertTrue(read.text.contains("线性代数第一章"), read.text)
        XCTAssertTrue(read.text.contains("特征值与特征向量"), read.text)
    }

    func testStoredDocxWithInconsistentUncompressedSizeIsRejected() {
        let entry = "word/document.xml"
        let data = Data("<w:p><w:r><w:t>完整的文档</w:t></w:r></w:p>".utf8)
        let original = makeStoredZip(name: entry, content: data)
        XCTAssertEqual(KnowledgeFiles.extractZipEntry(original, named: entry), data)
        let field = 30 + entry.utf8.count + data.count + 24
        var incorrect = original
        incorrect.replaceSubrange(field..<(field + 4), with: [0x01, 0, 0, 0])
        XCTAssertNil(KnowledgeFiles.extractZipEntry(incorrect, named: entry))
        incorrect.replaceSubrange(field..<(field + 4), with: [0x01, 0, 0, 0x02])
        XCTAssertNil(KnowledgeFiles.extractZipEntry(incorrect, named: entry))
    }

    func testDeflatedDocxPreservesChineseTextAndRejectsMismatchedLength() throws {
        // Standard raw-DEFLATE ZIP produced by Python zipfile, containing word/document.xml.
        let base64 = "UEsDBBQAAAAIAAAAIQAavgvBhwAAAKcAAAARAAAAd29yZC9kb2N1bWVudC54bWyzKbdKyU8uzU3NK1GoyM3JK7Yqt1XKKCkpsNLXL07OSM1NLNbLL0jNA8ql5RflJpYAuUXp+uX5RSkFRfnJqcXFmXnpuTn6RgYGZvq5iZl5SnY25VZJ+SmVILoARBSBiBK7p33dz/esfD6r5cmOtc+mtYPQwsU2+iApEFkEJgvAJES7PsJpdgBQSwECFAAUAAAACAAAACEAGr4LwYcAAACnAAAAEQAAAAAAAAAAAAAAgAEAAAAAd29yZC9kb2N1bWVudC54bWxQSwUGAAAAAAEAAQA/AAAAtgAAAAAA"
        var zip = try XCTUnwrap(Data(base64Encoded: base64))
        XCTAssertEqual(KnowledgeFiles.extractDocxText(zip), "压缩的中文文档")
        let directory = try XCTUnwrap(zip.range(of: Data([0x50, 0x4B, 0x01, 0x02])))
        zip[directory.lowerBound + 24] -= 1
        XCTAssertNil(KnowledgeFiles.extractDocxText(zip))
    }

    private func makeStoredZip(name: String, content: Data) -> Data {
        func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func u32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }
        let nameBytes = [UInt8](name.utf8)
        let size = UInt32(content.count)
        var out = Data()
        // Local file header
        out.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
        out.append(contentsOf: u16(20)) // version
        out.append(contentsOf: u16(0))  // flags
        out.append(contentsOf: u16(0))  // store
        out.append(contentsOf: u16(0) + u16(0)) // time/date
        out.append(contentsOf: u32(0))  // crc (unchecked by reader)
        out.append(contentsOf: u32(size))
        out.append(contentsOf: u32(size))
        out.append(contentsOf: u16(UInt16(nameBytes.count)))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: nameBytes)
        out.append(content)
        let cdOffset = UInt32(out.count)
        // Central directory header
        out.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
        out.append(contentsOf: u16(20) + u16(20))
        out.append(contentsOf: u16(0) + u16(0))
        out.append(contentsOf: u16(0) + u16(0))
        out.append(contentsOf: u32(0))
        out.append(contentsOf: u32(size) + u32(size))
        out.append(contentsOf: u16(UInt16(nameBytes.count)) + u16(0) + u16(0))
        out.append(contentsOf: u16(0) + u16(0) + u32(0) + u32(0))
        out.append(contentsOf: nameBytes)
        let cdSize = UInt32(out.count) - cdOffset
        // End of central directory
        out.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        out.append(contentsOf: u16(0) + u16(0))
        out.append(contentsOf: u16(1) + u16(1))
        out.append(contentsOf: u32(cdSize) + u32(cdOffset))
        out.append(contentsOf: u16(0))
        return out
    }

    func testProviderModelNameEndpointAndWireFormat() throws {
        let provider = EmbeddingProvider(baseURL: "https://api.example.com/v1", model: "text-embedding-3-small")
        XCTAssertTrue(provider.engineModel.hasPrefix("openai/v2/"))
        XCTAssertEqual(provider.engineModel, EmbeddingProvider(baseURL: "https://api.example.com/v1/embeddings", model: provider.model).engineModel)
        XCTAssertNotEqual(provider.engineModel, EmbeddingProvider(baseURL: "https://api.example.com:8443/v1", model: provider.model).engineModel)
        XCTAssertNotEqual(provider.engineModel, EmbeddingProvider(baseURL: "https://api.example.com/v2", model: provider.model).engineModel)
        XCTAssertEqual(provider.endpoint?.absoluteString, "https://api.example.com/v1/embeddings")
        XCTAssertNil(EmbeddingProvider(baseURL: "http://insecure.example.com", model: "m").endpoint, "only https")
        XCTAssertNil(EmbeddingProvider(baseURL: "https://user@api.example.com/v1", model: "m").endpoint)
        XCTAssertNil(EmbeddingProvider(baseURL: "https://api.example.com/v1?tenant=one", model: "m").endpoint)
        let body = try JSON.parse(EmbeddingProvider.requestBody(model: "m", texts: ["a", "b"]))
        XCTAssertEqual(body["model"].string, "m")
        XCTAssertEqual(body["input"].array.compactMap(\.string), ["a", "b"])
        // Out of order on purpose: `index` decides the position.
        let reply = #"{"data":[{"index":1,"embedding":[0.5,0.25]},{"index":0,"embedding":[1,0]}]}"#
        XCTAssertEqual(try EmbeddingProvider.parse(data(reply), count: 2), [[1, 0], [0.5, 0.25]])
        XCTAssertThrowsError(try EmbeddingProvider.parse(data(#"{"data":[{"index":0,"embedding":[1]}]}"#), count: 2))
        XCTAssertThrowsError(try EmbeddingProvider.parse(data(#"{"error":{"message":"bad key"}}"#), count: 1)) { error in
            XCTAssertEqual(error.localizedDescription, "bad key")
        }
    }

    func testEmbeddingDoesNotUseAnInactiveProvider() async {
        let stale = EmbeddingProvider(baseURL: "https://stale.invalid/\(UUID())", model: "synthetic")
        do {
            _ = try await stale.embed(["synthetic document"])
            XCTFail("An inactive provider must not receive a request")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testEmbeddingRejectsMalformedIndicesAndVectorValues() throws {
        for (count, reply) in [
            (1, #"{"data":[{"index":1e40,"embedding":[1]}]}"#),
            (1, #"{"data":[{"index":0.5,"embedding":[1]}]}"#),
            (1, #"{"data":[{"index":"0","embedding":[1]}]}"#),
            (2, #"{"data":[{"index":0,"embedding":[1]},{"index":0,"embedding":[2]}]}"#),
            (2, #"{"data":[{"index":0,"embedding":[1]},{"index":1,"embedding":[2,3]}]}"#),
            (1, #"{"data":[{"index":0,"embedding":[1,"bad"]}]}"#),
            (1, #"{"data":[{"index":0,"embedding":[1e40]}]}"#),
        ] {
            XCTAssertThrowsError(try EmbeddingProvider.parse(data(reply), count: count))
        }
        XCTAssertEqual(try EmbeddingProvider.parse(data(#"{"data":[{"embedding":[1]}]}"#), count: 1), [[1]])
    }

    /// Apple's sentence embedding, measured on the CI simulator (docs/PLAN.md §12 quotes these
    /// lines). Missing embeddings and a poor ranking are findings, not failures.
    func testEvaluateAppleSentenceEmbedding() {
        let cases: [(NLLanguage, String, String, String)] = [
            (.simplifiedChinese, "导数表示函数的变化率", "函数在一点的瞬时变化率就是导数", "今天下午去超市买苹果"),
            (.english, "The derivative measures how a function changes", "A derivative is the instantaneous rate of change", "I bought apples at the market"),
        ]
        var lines: [String] = []
        defer { record(lines) }
        for (language, query, related, unrelated) in cases {
            guard let embedding = NLEmbedding.sentenceEmbedding(for: language) else {
                lines.append("NLEMBED language=\(language.rawValue) available=false")
                continue
            }
            let near = embedding.distance(between: query, and: related, distanceType: .cosine)
            let far = embedding.distance(between: query, and: unrelated, distanceType: .cosine)
            let vector = embedding.vector(for: query)
            lines.append("NLEMBED language=\(language.rawValue) available=true dimension=\(embedding.dimension) revision=\(embedding.revision) vector=\(vector?.count ?? -1) near=\(near) far=\(far) order=\(near < far ? "ok" : "wrong")")
            XCTAssertEqual(vector?.count, embedding.dimension)
            // The order is recorded, not asserted: a poor ranking is a finding for DECISIONS, not a broken build.
        }
    }

    /// `xcodebuild -quiet` hides print(): keep the lines as a test attachment and, on the
    /// simulator, in the host's home folder, where the CI's Test summary step reads them.
    private func record(_ lines: [String]) {
        let text = lines.joined(separator: "\n") + "\n"
        print(text, terminator: "")
        let attachment = XCTAttachment(string: text)
        attachment.name = "NLEMBED"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let host = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"] {
            try? text.write(toFile: (host as NSString).appendingPathComponent("nlembed.txt"), atomically: true, encoding: .utf8)
        }
    }
}

private class MinerUFixture: URLProtocol {
    var uploadHost: String { "oss-mineru.openxlab.org.cn" }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let body: String
        switch (request.httpMethod, url.host, url.path) {
        case ("POST", "mineru.net", "/api/v1/agent/parse/file"):
            body = #"{"code":0,"data":{"task_id":"fixture","file_url":"https://\#(uploadHost)/signed.pdf"}}"#
        case ("PUT", "oss-mineru.openxlab.org.cn", "/signed.pdf"):
            body = ""
        case ("GET", "mineru.net", "/api/v1/agent/parse/fixture"):
            body = #"{"code":0,"data":{"state":"done","markdown_url":"https://cdn-mineru.openxlab.org.cn/result.md"}}"#
        case ("GET", "cdn-mineru.openxlab.org.cn", "/result.md"):
            body = "# Worksheet\n\n$$x^2 = 4$$\n"
        default:
            XCTFail("Unexpected MinerU request")
            client.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data(body.utf8))
        client.urlProtocolDidFinishLoading(self)
    }
}

private final class MinerUBadUploadFixture: MinerUFixture {
    override var uploadHost: String { "example.com" }
}
