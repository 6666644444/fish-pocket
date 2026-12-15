import Foundation
import XCTest
@testable import DshIOS

final class FilePreviewStatTests: XCTestCase {
    @MainActor
    func testConnectionLossReplaysOnlyTheSameStatOnce() async throws {
        let args: JSON = ["workspaceFileScopeId": "session-A", "path": "document.xlsx"]
        let reply: JSON = ["absolutePath": "/workspace/document.xlsx", "version": "v2"]
        for losses in 0...1 {
            var count = 0
            let result = try await FilePreviewStat.read(sessionId: "session-A", path: "document.xlsx", retryConnectionLoss: true, isCurrent: { true }) { method, payload in
                count += 1
                XCTAssertEqual(method, "workspaceFiles/stat")
                XCTAssertEqual(payload, args)
                if count <= losses { throw URLError(.networkConnectionLost) }
                return reply
            }
            XCTAssertEqual(result, reply)
            XCTAssertEqual(count, losses + 1)
        }
    }

    @MainActor
    func testSecondErrorIsTerminalAndDoesNotBecomeSuccess() async {
        let denied = EngineError(code: "AUTH", message: "denied", detail: .null)
        let errors: [Error] = [URLError(.networkConnectionLost), denied]
        for finalError in errors {
            var count = 0
            do {
                _ = try await FilePreviewStat.read(sessionId: "a", path: "b", retryConnectionLoss: true, isCurrent: { true }) { _, _ in
                    count += 1
                    if count == 1 { throw URLError(.networkConnectionLost) }
                    if count == 2 { throw finalError }
                    return .null
                }
                XCTFail("Unexpected preview success")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, (finalError as? URLError)?.code)
                XCTAssertEqual((error as? EngineError)?.code, (finalError as? EngineError)?.code)
            }
            XCTAssertEqual(count, 2)
        }
    }

    @MainActor
    func testNoRetryForBusinessErrorsOtherTransportsOrNonQuickLookReads() async {
        let cases: [(Error, Bool)] = [
            (EngineError(code: "AUTH", message: "The network connection was lost.", detail: .null), true),
            (URLError(.timedOut), true), (URLError(.cancelled), true), (CancellationError(), true),
            (POSIXError(.EINTR), true), (POSIXError(.ECONNRESET), true),
            (NSError(domain: "not-url", code: NSURLErrorNetworkConnectionLost), true),
            (URLError(.networkConnectionLost), false),
        ]
        for (failure, valid) in cases {
            var count = 0
            do {
                _ = try await FilePreviewStat.read(sessionId: "a", path: "b", retryConnectionLoss: valid, isCurrent: { true }) { _, _ in
                    count += 1
                    throw failure
                }
                XCTFail("Unexpected preview success")
            } catch {
                XCTAssertEqual((error as NSError).domain, (failure as NSError).domain)
                XCTAssertEqual((error as NSError).code, (failure as NSError).code)
            }
            XCTAssertEqual(count, 1)
        }
    }

    @MainActor
    func testGenerationChangeDiscardsBothRepliesAndFailuresOnEitherAttempt() async {
        for replacedAt in 1...2 {
            let failures: [Error?] = [nil, URLError(.networkConnectionLost), EngineError(code: "AUTH", message: "denied", detail: .null)]
            for failure in failures {
                var count = 0
                var generation = 1
                do {
                    _ = try await FilePreviewStat.read(sessionId: "a", path: "b", retryConnectionLoss: true,
                                                       isCurrent: { generation == 1 }) { _, _ in
                        count += 1
                        if count < replacedAt { throw URLError(.networkConnectionLost) }
                        generation += 1
                        if let failure { throw failure }
                        return ["absolutePath": "/stale"]
                    }
                    XCTFail("An obsolete preview must not consume a reply")
                } catch {
                    XCTAssertTrue(error is CancellationError, "The old error must not reach the next connection")
                }
                XCTAssertEqual(count, replacedAt)
            }
        }
    }

    func testOnlyPendingQuickLookRestartsOnReady() {
        let first = FilePreviewLoad(renderer: .unsupported, revision: 2, generation: 1)
        let next = FilePreviewLoad(renderer: .unsupported, revision: 2, generation: 2)
        XCTAssertNotEqual(first, next)
        XCTAssertTrue(next.needsRead(resolvedStatRevision: nil))
        XCTAssertFalse(next.needsRead(resolvedStatRevision: 2))
        XCTAssertTrue(next.needsRead(resolvedStatRevision: 1))
        for renderer in [FileRenderer.text, .markdown, .image, .webImage, .pdf] {
            XCTAssertEqual(FilePreviewLoad(renderer: renderer, revision: 2, generation: 1),
                           FilePreviewLoad(renderer: renderer, revision: 2, generation: 2))
        }
    }

    func testWatchWinsAgainstLateMetadataEvenAfterDeleteAndRestore() {
        var observation = FilePreviewObservation()
        observation.accept("old", startedAt: 0)
        let start = observation.revision
        observation.change(["absent": true])
        observation.accept("late", startedAt: start)
        XCTAssertTrue(observation.absent)
        observation.change(["absent": false, "version": "old"])
        observation.accept("late", startedAt: start)
        XCTAssertEqual(observation.version, "old")
        XCTAssertFalse(observation.absent)
        observation.change(["version": "new"])
        observation.accept("late", startedAt: start)
        XCTAssertEqual(observation.version, "new")
        let reload = observation.revision
        observation.accept("current", startedAt: reload)
        XCTAssertEqual(observation.version, "current")
    }

    @MainActor
    func testTaskCancelledWhileFirstReadWasInFlightCannotRetry() async {
        let task = Task { @MainActor in
            var count = 0
            do {
                _ = try await FilePreviewStat.read(sessionId: "a", path: "b", retryConnectionLoss: true, isCurrent: { true }) { _, _ in
                    count += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw URLError(.networkConnectionLost)
                }
                XCTFail("Unexpected preview success")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            return count
        }
        let count = await task.value
        XCTAssertEqual(count, 1)
    }
}
