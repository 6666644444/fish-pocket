import XCTest
@testable import DshIOS

final class ComposerReceiptTests: XCTestCase {
    @MainActor
    func testStaleReceiptsBecomeRetryableOnlyOnExplicitRejection() {
        let copy = URL(fileURLWithPath: "/tmp/fixture.dat")
        let file = DraftAttachment(name: "fixture.dat", bytes: 4, kind: .file(url: copy), upload: .ready(receiptId: "old"))
        let pending = DraftAttachment(name: "busy", bytes: 1, kind: .reading, upload: .reading(fraction: nil))
        let rejected = EngineError(code: "session/attachment-invalid", message: "", detail: ["details": ["reason": "FILE_NOT_STAGED"]])
        let restored = ComposerModel.retryableAttachments([file, pending], after: rejected)
        XCTAssertEqual(restored.count, 2)
        guard restored.count == 2, case .failed = restored[0].upload else { return XCTFail("Receipt cannot be retried") }
        XCTAssertEqual(restored[0].file, copy)
        XCTAssertEqual(restored[0].id, file.id)
        XCTAssertEqual(restored[1].upload, pending.upload)
        let timeout = ComposerModel.retryableAttachments([file], after: URLError(.timedOut))
        XCTAssertEqual(timeout.first?.upload, file.upload)
        let unsupported = EngineError(code: "session/attachment-invalid", message: "", detail: ["details": ["reason": "INVALID_IMAGE"]])
        let unchanged = ComposerModel.retryableAttachments([file], after: unsupported)
        XCTAssertEqual(unchanged.first?.upload, file.upload)
    }
}
