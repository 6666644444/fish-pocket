import Foundation
import PDFKit

enum PDFImportParser: String, Sendable {
    case local, vision, mineru, docling

    var label: String {
        switch self {
        case .local: String(localized: "本机自动")
        case .vision: "Apple Vision"
        case .mineru: "MinerU"
        case .docling: "Docling"
        }
    }
}

struct KnowledgePDFImport {
    let source: URL
    let token: String?
    let parser: PDFImportParser
    let sections: [KnowledgePDFSection]
    let emptyPages: [Int]
    let missedRanges: [String]
    let usedOCR: Bool

    static func copySource(_ url: URL) throws -> (source: URL, token: String?) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let preserve = (1 ... 64 * 1024 * 1024).contains(size)
        let token = UUID().uuidString
        let dir = preserve
            ? EnginePaths.dshHome.appendingPathComponent("learning/pdf-imports", isDirectory: true)
            : FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let staged = dir.appendingPathComponent(token).appendingPathExtension("pdf")
        try FileManager.default.copyItem(at: url, to: staged)
        return (staged, preserve ? token : nil)
    }

    static func parse(_ source: URL, token: String?, parser: PDFImportParser, docling: URL?) async throws -> Self {
        guard let pdf = PDFDocument(url: source), !pdf.isLocked, (1 ... 5_000).contains(pdf.pageCount) else {
            throw KnowledgeImportError.unreadablePDF
        }
        if parser == .local || parser == .vision {
            let local = try KnowledgeFiles.extractPDF(pdf, forceOCR: parser == .vision)
            if local.sections.isEmpty && token == nil { throw KnowledgeImportError.scannedPDF }
            return Self(source: source, token: token, parser: parser, sections: local.sections, emptyPages: local.emptyPages, missedRanges: [], usedOCR: local.usedOCR)
        }

        var sections: [KnowledgePDFSection] = []
        var missed: [String] = []
        var offset = 0
        let batchSize = parser == .mineru ? 20 : 30
        let maximumBatchBytes = parser == .mineru ? 10 * 1024 * 1024 : 24 * 1024 * 1024
        var characters = 0
        while offset < pdf.pageCount {
            try Task.checkCancellation()
            var length = min(batchSize, pdf.pageCount - offset)
            var data = makeBatch(pdf, offset: offset, length: length)
            while length > 1 && (data?.count ?? Int.max) > maximumBatchBytes {
                length = max(1, length / 2)
                data = makeBatch(pdf, offset: offset, length: length)
            }
            let start = offset + 1
            let end = offset + length
            do {
                guard let data, data.count <= maximumBatchBytes else { throw KnowledgeImportError.unreadablePDF }
                let recognized: [KnowledgePDFSection]
                if parser == .mineru {
                    let value = try await MinerUPDF.markdown(from: data)
                    recognized = [.init(pageStart: start, pageEnd: end, text: value)]
                } else if let docling {
                    recognized = try await DoclingPDF.sections(data, endpoint: docling, start: start, count: length)
                } else {
                    throw KnowledgeImportError.unreadablePDF
                }
                for page in recognized {
                    characters += page.text.unicodeScalars.count + 2
                    guard characters <= KnowledgeFiles.maxCharacters else { throw KnowledgeImportError.tooLong(characters) }
                    sections.append(page)
                }
            } catch DoclingPDF.Failure.destinationChanged {
                // The user approved a specific destination. Do not continue
                // the import or record a local fallback as a Docling result.
                throw DoclingPDF.Failure.destinationChanged
            } catch let error as KnowledgeImportError {
                if case .tooLong = error { throw error }
                try Task.checkCancellation()
                let recovered = try recover(pdf, offset, length)
                sections.append(contentsOf: recovered)
                characters += recovered.reduce(0) { $0 + $1.text.unicodeScalars.count + 2 }
                missed.append(start == end ? String(start) : "\(start)–\(end)")
            } catch {
                try Task.checkCancellation()
                let recovered = try recover(pdf, offset, length)
                sections.append(contentsOf: recovered)
                characters += recovered.reduce(0) { $0 + $1.text.unicodeScalars.count + 2 }
                missed.append(start == end ? String(start) : "\(start)–\(end)")
            }
            guard characters <= KnowledgeFiles.maxCharacters else { throw KnowledgeImportError.tooLong(characters) }
            offset += length
        }
        if sections.isEmpty && token == nil { throw KnowledgeImportError.scannedPDF }
        let covered = Set(sections.flatMap { $0.pageStart ... $0.pageEnd })
        let empty = (1 ... pdf.pageCount).filter { !covered.contains($0) }
        return Self(source: source, token: token, parser: parser, sections: sections, emptyPages: empty, missedRanges: missed, usedOCR: false)
    }

    private static func recover(_ pdf: PDFDocument, _ offset: Int, _ length: Int) throws -> [KnowledgePDFSection] {
        let batch = PDFDocument()
        for index in offset ..< offset + length {
            if let page = pdf.page(at: index)?.copy() as? PDFPage { batch.insert(page, at: batch.pageCount) }
            else { batch.insert(PDFPage(), at: batch.pageCount) }
        }
        return try KnowledgeFiles.extractPDF(batch).sections.map {
            .init(pageStart: $0.pageStart + offset, pageEnd: $0.pageEnd + offset, text: $0.text)
        }
    }

    private static func makeBatch(_ pdf: PDFDocument, offset: Int, length: Int) -> Data? {
        autoreleasepool {
            let batch = PDFDocument()
            for index in offset ..< offset + length {
                guard let page = pdf.page(at: index)?.copy() as? PDFPage else { return nil }
                batch.insert(page, at: batch.pageCount)
            }
            return batch.dataRepresentation()
        }
    }
}
