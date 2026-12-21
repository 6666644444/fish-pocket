import XCTest
@testable import DshIOS

final class OfficePreviewTests: XCTestCase {
    // Independently encoded DEFLATE packages. Sheet1 has no cached value
    // for A4, a stale zero in AA4, an unsupported function and a cycle.
    private let workbook = "UEsDBBQAAAAIAAAAIQBj850ffwAAAJQAAAAPAAAAeGwvd29ya2Jvb2sueG1sNY6xDcIwEEVXiTwAFygoLNsVixhzxlZin3XnCHoWYQ3EOkisQQpSfT29V3xzI57ORNNwL3MVzVal3psGkJCweNlRw7q6SFx8X5GvQDHmgCcKS8Ha4TCOR2Ccfc9UJeUmyhlJiF3+O1Rf0Krv+/F5PdXAOl+s4r0CZ2ALYXviflBLAwQUAAAACAAAACEAd3LGR3wAAACuAAAAGgAAAHhsL19yZWxzL3dvcmtib29rLnhtbC5yZWxzVY4xDgIhEEWvsuEAO7sWFga2srE1XoDgsBCBIcwY19tLbFyrn/eLl6evmKxEKhxi5UXvcbjcjWqzGm7vikYFkXoCYBcwWx6pYtly8tSylY5tBfI+OjyTe2YsAodpOkLb++FF7cEBUbrUthXFKNjS72b4zjx2s4JFw3/eB1BLAwQUAAAACAAAACEAkSS/Ah4AAAAhAAAAFAAAAHhsL3NoYXJlZFN0cmluZ3MueG1ssykuLrGzKc60symxe9aw+2V7v40+UEAfJKIPkgMAUEsDBBQAAAAIAAAAIQDoMjet9gAAAEACAAAYAAAAeGwvd29ya3NoZWV0cy9zaGVldDEueG1sdZLBjoIwEIbvPkXTeBAvXVrAakqTKrvZi9lE18QrKkazKgmw6uNbpluwbjiUlJnvn386rbjlxU95yLJKim1+KuGLzsdLjCnH6JzeY+xHjAcYHY67XabjPiZSEAODMkmrVPZEkd9QUad1jXqjfIyqGJf6/yrfBLnWKr0019K0oSlwYQfHGo4BN+7ggoard3u5XM0Hik4U8wTZG4FJ/+X7qh8MKeS6mwxt0WkIoq/vz/fFQAXePx1QM0MloWuZmPCsDbsu0fOIbZsRnJZztzMrGQGnh7wBrCp+M7eV6ciZQuS53rYOt37rj4RDKcpeHEl71YK0j+YBUEsBAhQAFAAAAAgAAAAhAGPznR9/AAAAlAAAAA8AAAAAAAAAAAAAAIABAAAAAHhsL3dvcmtib29rLnhtbFBLAQIUABQAAAAIAAAAIQB3csZHfAAAAK4AAAAaAAAAAAAAAAAAAACAAawAAAB4bC9fcmVscy93b3JrYm9vay54bWwucmVsc1BLAQIUABQAAAAIAAAAIQCRJL8CHgAAACEAAAAUAAAAAAAAAAAAAACAAWABAAB4bC9zaGFyZWRTdHJpbmdzLnhtbFBLAQIUABQAAAAIAAAAIQDoMjet9gAAAEACAAAYAAAAAAAAAAAAAACAAbABAAB4bC93b3Jrc2hlZXRzL3NoZWV0MS54bWxQSwUGAAAAAAQABAANAQAA3AIAAAAA"
    // Presentation order is 2 then 1. Only slide 2 embeds an internal PNG.
    private let presentation = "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"

    func testSheetRecalculatesMissingAndStaleValuesOrKeepsTheFormula() throws {
        let book = try OfficePackage(XCTUnwrap(Data(base64Encoded: workbook)))
        let sheet = try XCTUnwrap(OfficeSheet.read(book).first)
        XCTAssertEqual(sheet.name, "练习")
        XCTAssertNil(sheet.values[.init(6, 1)])
        XCTAssertNil(sheet.values[.init(8, 16384)])
        XCTAssertEqual(sheet.values[.init(7, 1)], "TRUE")
        XCTAssertEqual(sheet.values[.init(7, 2)], "=SUM(A2:A6)")
        XCTAssertEqual(sheet.values[.init(1, 1)], "总量")
        XCTAssertEqual(sheet.values[.init(4, 1)], "14")
        XCTAssertEqual(sheet.values[.init(4, 27)], "28")
        XCTAssertEqual(OfficeSheet.Address.label(27), "AA")
        XCTAssertEqual(sheet.values[.init(5, 2)], "=OTHER(A4)")
        XCTAssertEqual(sheet.values[.init(5, 3)], "=D5")
        XCTAssertEqual(sheet.values[.init(5, 4)], "=C5")
    }

    func testSlideUsesPresentationOrderAndOnlyEmbeddedMedia() throws {
        let data = try XCTUnwrap(Data(base64Encoded: presentation))
        let slides = try OfficeSlide.read(OfficePackage(data))
        XCTAssertEqual(slides.map { $0.items.first?.text ?? "" }, ["标题", "第二页"])
        XCTAssertEqual(slides.first?.items.count, 2)
        XCTAssertEqual(slides.first?.items.filter { $0.image != nil }.count, 1)
        XCTAssertFalse(try XCTUnwrap(slides.last).items.contains { $0.image != nil })
    }

    func testOfficePreviewRejectsBrokenZipAndInvalidXML() throws {
        var raw = try XCTUnwrap(Data(base64Encoded: workbook))
        XCTAssertThrowsError(try OfficePackage(Data(raw.dropLast())))
        raw[30] ^= 1
        XCTAssertThrowsError(try OfficePackage(raw))
        let bad = try OfficePackage(XCTUnwrap(Data(base64Encoded: "UEsDBBQAAAAIAAAAIQADOnhYEgAAABAAAAAMAAAAZG9jdW1lbnQueG1ss1F08XcOiQxwVcizs8nTtwMAUEsBAhQAFAAAAAgAAAAhAAM6eFgSAAAAEAAAAAwAAAAAAAAAAAAAAIABAAAAAGRvY3VtZW50LnhtbFBLBQYAAAAAAQABADoAAAA8AAAAAAA=")))
        XCTAssertThrowsError(try bad.xml("document.xml"))
        XCTAssertEqual(OfficePackage.checksum(Data("123456789".utf8)), 0xcbf43926)
    }

    func testOfficePreviewOnlyReadsTheOriginalFile() throws {
        let data = try XCTUnwrap(Data(base64Encoded: workbook))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(OfficeDocument.supports("账单.XLSX"))
        XCTAssertTrue(OfficeDocument.supports("讲义.pptx"))
        XCTAssertFalse(OfficeDocument.supports("原件.docx"))
        guard case .sheets(let sheets) = try OfficeDocument.load(url: url, name: "账单.XLSX")
        else { return XCTFail("Wrong document type") }
        XCTAssertEqual(sheets.count, 1)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }
}
