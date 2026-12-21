import XCTest
@testable import DshIOS

final class OfficePreviewTests: XCTestCase {
    // Independently encoded DEFLATE packages. Sheet1 has no cached value
    // for A4, a stale zero in AA4, an unsupported function and a cycle.
    private let workbook = "UEsDBBQAAAAIAAAAIQBj850ffwAAAJQAAAAPAAAAeGwvd29ya2Jvb2sueG1sNY6xDcIwEEVXiTwAFygoLNsVixhzxlZin3XnCHoWYQ3EOkisQQpSfT29V3xzI57ORNNwL3MVzVal3psGkJCweNlRw7q6SFx8X5GvQDHmgCcKS8Ha4TCOR2Ccfc9UJeUmyhlJiF3+O1Rf0Krv+/F5PdXAOl+s4r0CZ2ALYXviflBLAwQUAAAACAAAACEAd3LGR3wAAACuAAAAGgAAAHhsL19yZWxzL3dvcmtib29rLnhtbC5yZWxzVY4xDgIhEEWvsuEAO7sWFga2srE1XoDgsBCBIcwY19tLbFyrn/eLl6evmKxEKhxi5UXvcbjcjWqzGm7vikYFkXoCYBcwWx6pYtly8tSylY5tBfI+OjyTe2YsAodpOkLb++FF7cEBUbrUthXFKNjS72b4zjx2s4JFw3/eB1BLAwQUAAAACAAAACEAkSS/Ah4AAAAhAAAAFAAAAHhsL3NoYXJlZFN0cmluZ3MueG1ssykuLrGzKc60symxe9aw+2V7v40+UEAfJKIPkgMAUEsDBBQAAAAIAAAAIQBVor00bwEAAOMDAAAYAAAAeGwvd29ya3NoZWV0cy9zaGVldDEueG1sdZNNb4JAEIbv/RWbjQdpDzDLgmDWTVDa9NKYtDbpFStEU63JQrX9990PFgTlAIGZZz723Rl2PoqvcpvnFWefx32p3+iw+55hEmF0yH5nGEI/ohhtd5tNLu2AXc5cA+vINKsyfsfE8YyEcssc6iMBjKoZLuX/iXvMPako+UiupUlDE80FA5zfcL7m4gGONpz6Kvjb+8s4IdPEd5hbmADjrv2jZETvifYNNxnYpPNABy1Xz4+v44Q6V3GaWhgqDbolU2NetOZulfBSYttmqE8bRd3ObMhEc1LktcYq8ZN3W5lPOiqETre2zRPZeh9PaaRTEf92xbjpLO7dl6mnrIXqKBMi+8NI5IWyTufgYZ7E0wS8Rm4AGBBcwXaIPIzKeuhMCe2UExDHPdm1o+ASeIABjeFiOqE3SHV2aBVT7UJvcBYXgDmXM1SL3LpQIFahjVybVbbe57VK0iXr+Wa7rpK1CwBmAyilvSty221kbrvX/1BLAQIUABQAAAAIAAAAIQBj850ffwAAAJQAAAAPAAAAAAAAAAAAAACAAQAAAAB4bC93b3JrYm9vay54bWxQSwECFAAUAAAACAAAACEAd3LGR3wAAACuAAAAGgAAAAAAAAAAAAAAgAGsAAAAeGwvX3JlbHMvd29ya2Jvb2sueG1sLnJlbHNQSwECFAAUAAAACAAAACEAkSS/Ah4AAAAhAAAAFAAAAAAAAAAAAAAAgAFgAQAAeGwvc2hhcmVkU3RyaW5ncy54bWxQSwECFAAUAAAACAAAACEAVaK9NG8BAADjAwAAGAAAAAAAAAAAAAAAgAGwAQAAeGwvd29ya3NoZWV0cy9zaGVldDEueG1sUEsFBgAAAAAEAAQADQEAAFUDAAAAAA=="
    // Presentation order is 2, hidden 3, 1. Slide 2 reuses one internal PNG with different crops.
    private let presentation = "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"

    func testSheetRecalculatesMissingAndStaleValuesOrKeepsTheFormula() throws {
        let book = try OfficePackage(XCTUnwrap(Data(base64Encoded: workbook)))
        let sheet = try XCTUnwrap(OfficeSheet.read(book).first)
        XCTAssertEqual(sheet.name, "练习")
        XCTAssertTrue(sheet.truncated)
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
        // An array follower has only <v>. A hidden data-table anchor also owns visible cells.
        XCTAssertEqual(sheet.values[.init(9, 2)], "=A9:A10*2")
        XCTAssertEqual(sheet.values[.init(10, 2)], "ƒx —")
        XCTAssertEqual(sheet.values[.init(10, 3)], "=B10+1")
        XCTAssertNil(sheet.values[.init(10, 1)]) // styled A10 is empty
        XCTAssertEqual(sheet.values[.init(11, 2)], "14")
        XCTAssertEqual(sheet.values[.init(11, 3)], "=SUM(B9:B10)")
        XCTAssertEqual(sheet.values[.init(13, 1)], "ƒx —")
        let input = OfficeSheet.Address(1, 1)
        var arithmetic = OfficeArithmetic(values: [input: 5], formulas: [
            .init(1, 2): "SUM(A1:A10000)", .init(2, 2): "SUM(A1:A10000)"
        ], occupied: [input])
        arithmetic.remaining = 10003
        var limited = arithmetic
        limited.remaining = 50
        XCTAssertNil(limited.number(.init(1, 2)))
        XCTAssertTrue(limited.aggregates.isEmpty)
        XCTAssertEqual(arithmetic.number(.init(1, 2)), 5)
        XCTAssertEqual(arithmetic.number(.init(2, 2)), 5)
    }

    func testSlideUsesPresentationOrderAndOnlyEmbeddedMedia() throws {
        let data = try XCTUnwrap(Data(base64Encoded: presentation))
        let slides = try OfficeSlide.read(OfficePackage(data))
        XCTAssertEqual(slides.map { $0.items.first?.text ?? "" }, ["标题", "第二页"])
        XCTAssertEqual(slides.map(\.number), [1, 3])
        let first = try XCTUnwrap(slides.first)
        XCTAssertEqual(first.items.count, 4)
        XCTAssertEqual(first.items.filter { !$0.text.isEmpty }.map(\.text), ["标题", "12\n34"])
        XCTAssertEqual(first.items.compactMap { $0.image?.width }, [70, 35])
        XCTAssertEqual(first.items.compactMap { $0.image?.height }, [50, 50])
        XCTAssertTrue(first.truncated) // malformed crops must never fall back to the full image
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
