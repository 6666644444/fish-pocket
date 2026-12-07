import Foundation
import PDFKit
import UIKit
import XCTest
@testable import DshIOS

final class PDFPageExportTests: XCTestCase {
    private func fixture(_ labels: [String], at target: URL) throws {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 320, height: 320))
        try renderer.writePDF(to: target) { context in
            for label in labels {
                context.beginPage()
                (label as NSString).draw(at: CGPoint(x: 24, y: 24), withAttributes: [.font: UIFont.systemFont(ofSize: 18)])
            }
        }
    }

    func testSelectedPagesReopenInOrderAndOriginalRemainsUnchanged() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let source = root.appending(path: "sample.pdf")
        try fixture(["First page", "Second page selected", "Third page selected"], at: source)
        let original = try Data(contentsOf: source)
        let selection = try PDFPageExport.inspect(source)
        XCTAssertEqual(selection.count, 3)
        let output = try PDFPageExport.copy(from: source, selection: selection, pages: 2...3, into: root)
        let copy = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(copy.pageCount, 2)
        let parsedOriginal = try XCTUnwrap(PDFDocument(data: original))
        XCTAssertEqual(copy.page(at: 0)?.string, parsedOriginal.page(at: 1)?.string)
        XCTAssertEqual(copy.page(at: 1)?.string, parsedOriginal.page(at: 2)?.string)
        XCTAssertTrue(copy.page(at: 0)?.string?.contains("selected") == true)
        XCTAssertFalse(copy.string?.contains("First page") == true)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let thumbnail = copy.page(at: 0)?.thumbnail(of: CGSize(width: 160, height: 160), for: .cropBox)
        XCTAssertNotNil(thumbnail?.cgImage)
        XCTAssertThrowsError(try PDFPageExport.copy(from: source, selection: selection, pages: 2...4, into: root)) {
            XCTAssertEqual($0 as? PDFPageExport.Failure, .range)
        }
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: source.path)
        XCTAssertThrowsError(try PDFPageExport.copy(from: source, selection: selection, pages: 2...3, into: root)) {
            XCTAssertEqual($0 as? PDFPageExport.Failure, .changed)
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path).count, 2)
    }

    func testWholeDocumentExportPreservesOriginalBytes() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let source = root.appending(path: "原件.pdf")
        try fixture(["中文原件", "Sign and share the complete document"], at: source)
        let original = try Data(contentsOf: source)
        let selection = try PDFPageExport.inspect(source)
        let output = try PDFPageExport.copy(from: source, selection: selection, pages: 1...selection.count, into: root)
        XCTAssertNotEqual(output, source)
        XCTAssertEqual(try Data(contentsOf: output), original)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(PDFDocument(url: output)?.pageCount, 2)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: source.path)
        XCTAssertThrowsError(try PDFPageExport.copy(from: source, selection: selection, pages: 1...2, into: root)) {
            XCTAssertEqual($0 as? PDFPageExport.Failure, .changed)
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path).count, 2)
    }

    func testChineseExportNeverDeliversChangedCopyableText() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let source = root.appending(path: "sample.pdf")
        try fixture(["First page", "第二页 selected", "第三页 selected"], at: source)
        let original = try Data(contentsOf: source)
        let input = try XCTUnwrap(PDFDocument(data: original))
        let selection = try PDFPageExport.inspect(source)
        // Some PDFKit releases rewrite CJK radicals. Others can preserve the text.
        // In either case a successful export must preserve every Unicode scalar.
        do {
            let url = try PDFPageExport.copy(from: source, selection: selection, pages: 2...3, into: root)
            let copy = try XCTUnwrap(PDFDocument(url: url))
            XCTAssertEqual(copy.pageCount, 2)
            for index in 0..<2 {
                let actual = try XCTUnwrap(copy.page(at: index)?.string)
                let expected = try XCTUnwrap(input.page(at: index + 1)?.string)
                XCTAssertTrue(expected.contains("selected"))
                XCTAssertEqual(Array(actual.unicodeScalars), Array(expected.unicodeScalars))
            }
        } catch PDFPageExport.Failure.textChanged {
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), [source.lastPathComponent])
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
}
