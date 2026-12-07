import Foundation
import PDFKit

enum PDFPageExport {
    enum Failure: LocalizedError, Equatable {
        case unavailable, range, changed, write, textChanged

        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "无法从此 PDF 导出页面")
            case .range: String(localized: "请输入有效的页码范围")
            case .changed: String(localized: "文件已更新，当前显示为旧内容")
            case .write: String(localized: "导出失败")
            case .textChanged: String(localized: "导出会改变所选页面中可复制的文字，已保留原文件")
            }
        }
    }

    struct SourceVersion: Equatable, Sendable {
        let bytes: Int
        let modified: Date
        let system: UInt64?
        let fileNumber: UInt64?

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let bytes = (attributes[.size] as? NSNumber)?.intValue,
                  let modified = attributes[.modificationDate] as? Date else {
                throw Failure.unavailable
            }
            self.bytes = bytes
            self.modified = modified
            self.system = (attributes[.systemNumber] as? NSNumber)?.uint64Value
            self.fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        }
    }

    struct Selection: Sendable {
        let count: Int
        fileprivate let version: SourceVersion
    }

    private static func open(_ url: URL) throws -> PDFDocument {
        guard let document = PDFDocument(url: url), !document.isLocked, !document.isEncrypted,
              document.allowsCopying, document.pageCount > 0 else { throw Failure.unavailable }
        return document
    }

    static func inspect(_ url: URL) throws -> Selection {
        let version = try SourceVersion(url)
        let count = try open(url).pageCount
        guard try SourceVersion(url) == version else { throw Failure.changed }
        return Selection(count: count, version: version)
    }

    /// Copies the range into a separate PDF. `pages` uses the labels in the UI,
    /// from 1 through the source page count, in document order.
    static func copy(from url: URL, selection: Selection, pages: ClosedRange<Int>, into temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        try Task.checkCancellation()
        let version = try SourceVersion(url)
        guard version == selection.version else { throw Failure.changed }
        let source = try open(url)
        guard pages.lowerBound > 0, pages.upperBound <= source.pageCount else { throw Failure.range }
        let manager = FileManager.default
        let folder = temporaryDirectory.appendingPathComponent("pdf-pages-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        var finished = false
        defer { if !finished { try? manager.removeItem(at: folder) } }
        let name = url.deletingPathExtension().lastPathComponent
        let output = folder.appendingPathComponent("\(name.prefix(100))-\(pages.lowerBound)-\(pages.upperBound).pdf")
        if pages.lowerBound == 1, pages.count == source.pageCount {
            // A whole-document export needs no PDF writer. Copy the original
            // bytes so font maps, widgets, outlines and signatures survive.
            do { try manager.copyItem(at: url, to: output) }
            catch { throw Failure.write }
            guard (try? SourceVersion(url)) == version else { throw Failure.changed }
            guard try SourceVersion(output).bytes == version.bytes,
                  (try? open(output).pageCount) == source.pageCount else { throw Failure.write }
            guard (try? SourceVersion(url)) == version else { throw Failure.changed }
            try Task.checkCancellation()
            finished = true
            return output
        }

        let result = PDFDocument()
        for pageNumber in pages {
            try Task.checkCancellation()
            guard let original = source.page(at: pageNumber - 1),
                  !original.annotations.contains(where: { $0.type == "Widget" }),
                  let page = original.copy() as? PDFPage else { throw Failure.unavailable }
            result.insert(page, at: result.pageCount)
        }
        guard result.write(to: output), let reopened = PDFDocument(url: output), reopened.pageCount == pages.count else {
            throw Failure.write
        }
        for (offset, pageNumber) in pages.enumerated() {
            try Task.checkCancellation()
            guard let original = source.page(at: pageNumber - 1), let copied = reopened.page(at: offset) else {
                throw Failure.write
            }
            // The writer can substitute CJK radical code points even when a page
            // looks identical. Verify the copy/paste text before sharing the result.
            guard (original.string ?? "").unicodeScalars.elementsEqual((copied.string ?? "").unicodeScalars) else {
                throw Failure.textChanged
            }
        }
        guard (try? SourceVersion(url)) == version else { throw Failure.changed }
        try Task.checkCancellation()
        finished = true
        return output
    }
}
