import UIKit
import XCTest
@testable import DshIOS

final class SessionHistoryPageTests: XCTestCase {
    private func userRecord(_ seq: Int, _ text: String) -> JSON {
        ["event": ["type": "user/message", "seq": .number(Double(seq)), "data": [
            "source": ["kind": "user"], "content": [["type": "text", "text": .string(text)]],
        ]]]
    }

    @MainActor
    func testLatePageDoesNotJoinAReplacementSnapshotWithTheSameCursor() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "history-fixture", app: app)
        func snapshot(_ text: String) -> JSON {
            ["type": "snapshot", "cursor": 42, "hasMore": true, "records": .array([userRecord(20, text)])]
        }
        let address: JSON = ["kind": "subagent", "parentSessionId": "parent-fixture", "childId": "history-fixture"]
        model.subagentAddress = address
        model.apply(snapshot("original"))
        var stalePrependCount = 0
        await model.loadOlder(beforePrepending: { stalePrependCount += 1 }) { args in
            XCTAssertEqual(args["request"]["address"], address)
            XCTAssertEqual(args["request"]["throughSeq"].int, 42)
            XCTAssertEqual(args["request"]["beforeSeq"].int, 20)
            await Task.yield()
            model.apply(snapshot("replacement"))
            return ["cursor": 42, "hasMore": false, "records": .array([self.userRecord(19, "stale")])]
        }
        XCTAssertEqual(stalePrependCount, 0)
        XCTAssertEqual(model.items.count, 1)
        XCTAssertTrue(model.hasMoreHistory)
        XCTAssertFalse(model.loadingOlder)

        var acceptedPrependCount = 0
        await model.loadOlder(beforePrepending: { acceptedPrependCount += 1 }) { _ in
            ["cursor": 42, "hasMore": false, "records": .array([self.userRecord(19, "valid")])]
        }
        XCTAssertEqual(acceptedPrependCount, 1)
        XCTAssertEqual(model.items.compactMap { item -> String? in
            if case .user(_, let text, _, _) = item { return text }
            return nil
        }, ["valid", "replacement"])
        XCTAssertFalse(model.hasMoreHistory)
    }

    @MainActor
    func testPinnedHistoryJoinsOnceWhileNewEventsAdvanceTheLiveCursor() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "history-fixture", app: app)
        model.apply(["type": "snapshot", "cursor": 42, "hasMore": true,
                     "records": .array([userRecord(20, "existing")])])
        var prepends = 0
        await model.loadOlder(beforePrepending: { prepends += 1 }) { args in
            XCTAssertEqual(args["request"]["throughSeq"].int, 42)
            model.apply(["type": "event", "event": self.userRecord(43, "live")["event"]])
            await model.loadOlder { _ in
                XCTFail("A second scroll trigger must not fetch the same page while it is pending")
                return self.reply([])
            }
            return ["cursor": 42, "hasMore": true, "records": .array([self.userRecord(19, "older")])]
        }
        await model.loadOlder(beforePrepending: { prepends += 1 }) { args in
            XCTAssertEqual(args["request"]["throughSeq"].int, 43)
            XCTAssertEqual(args["request"]["beforeSeq"].int, 19)
            return self.reply([], cursor: 43)
        }

        XCTAssertEqual(prepends, 2, "The final empty page still removes the loading row")
        XCTAssertEqual(model.items.compactMap { item -> String? in
            if case .user(_, let text, _, _) = item { return text }
            return nil
        }, ["older", "existing", "live"])
        XCTAssertFalse(model.hasMoreHistory)
        XCTAssertFalse(model.loadingOlder)
    }

    @MainActor
    func testFetchedPageWaitsForDecelerationAndCapturesTheSettledAnchorOnce() async throws {
        final class Scroll: UIScrollView {
            var coasting = true
            override var isDecelerating: Bool { coasting }
        }
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "history-fixture", app: app)
        model.apply(["type": "snapshot", "cursor": 42, "hasMore": true,
                     "records": .array([userRecord(20, "current")])])
        let box = TimelineScroll.Box()
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        let scroll = Scroll(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        box.scrollView = scroll
        XCTAssertTrue(box.canPrependHistory, "A detached view must not hold a reply")
        window.addSubview(scroll)
        defer { scroll.removeFromSuperview(); window.isHidden = true }
        XCTAssertFalse(box.canPrependHistory)
        let pending = expectation(description: "Reply held during deceleration")
        var checks = 0
        var anchors = 0
        let load = Task { @MainActor in
            await model.loadOlder(canPrepend: {
                checks += 1
                if checks == 1 { pending.fulfill() }
                return box.canPrependHistory
            }, beforePrepending: {
                XCTAssertFalse(scroll.isDecelerating)
                XCTAssertTrue(model.loadingOlder)
                XCTAssertEqual(model.items.first?.id, "u20")
                anchors += 1
            }) { _ in
                ["cursor": 42, "hasMore": false, "records": .array([self.userRecord(19, "older")])]
            }
        }
        defer { load.cancel() }
        await fulfillment(of: [pending], timeout: 3)
        XCTAssertTrue(model.loadingOlder)
        XCTAssertEqual(anchors, 0)
        XCTAssertEqual(model.items.map(\.id), ["u20"])
        await model.loadOlder { _ in
            XCTFail("A held reply must keep its single-flight reservation")
            return self.reply([])
        }
        model.apply(["type": "event", "event": userRecord(43, "live")["event"]])
        scroll.coasting = false
        await load.value
        XCTAssertEqual(anchors, 1)
        XCTAssertEqual(model.items.map(\.id), ["u19", "u20", "u43"])
        XCTAssertFalse(model.loadingOlder)
        XCTAssertFalse(model.hasMoreHistory)
    }

    @MainActor
    func testHeldHistoryDropsOnCancellationOrSameCursorReplacement() async throws {
        for replace in [true, false] {
            let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
            let model = SessionModel(sessionId: "history-fixture", app: app)
            let snapshot: JSON = ["type": "snapshot", "cursor": 42, "hasMore": true,
                                  "records": .array([userRecord(20, "current")])]
            model.apply(snapshot)
            let pending = expectation(description: "Pending history reply")
            var held = true
            var first = true
            let load = Task { @MainActor in
                await model.loadOlder(canPrepend: {
                    if first { first = false; pending.fulfill() }
                    return !held
                }, beforePrepending: { XCTFail("Stale anchor") }) { _ in
                    ["cursor": 42, "hasMore": false, "records": .array([self.userRecord(19, "stale")])]
                }
            }
            defer { load.cancel() }
            await fulfillment(of: [pending], timeout: 3)
            XCTAssertTrue(model.loadingOlder)
            if replace { model.apply(snapshot) } else { load.cancel() }
            held = false
            await load.value
            XCTAssertEqual(model.items.map(\.id), ["u20"])
            XCTAssertTrue(model.hasMoreHistory)
            XCTAssertFalse(model.loadingOlder)
        }
    }

    @MainActor
    func testAutomaticHistoryChecksTheRestoredViewportBeforeAnotherRequest() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "history-fixture", app: app)
        model.apply(["type": "snapshot", "cursor": 240, "hasMore": true,
                     "records": .array((211...240).map { userRecord($0, "existing") })])

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentSize = CGSize(width: 320, height: 8000)
        defer { scroll.removeFromSuperview(); window.isHidden = true }
        let box = TimelineScroll.Box()
        box.scrollView = scroll
        let sentinel = HistorySentinel(frame: CGRect(x: 0, y: 20, width: 320, height: 36))
        scroll.addSubview(sentinel)
        let oldRow = UIView(frame: CGRect(x: 0, y: 76, width: 320, height: 100))
        scroll.addSubview(oldRow)
        box.track(oldRow, id: "u211")

        // Visibility is published on the next main turn, not from inside layout.
        func flush() async {
            await withCheckedContinuation { (settled: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { settled.resume() }
            }
        }
        let first = try XCTUnwrap(model.automaticHistoryPage)
        sentinel.bind(to: box, page: first)
        await flush()
        XCTAssertNil(box.historyOffer)
        window.addSubview(scroll) // Late mount, unchanged geometry.
        await flush()
        let original = try XCTUnwrap(box.historyOffer)
        XCTAssertTrue(box.canLoadOlder(original, in: model))
        await model.loadOlder(beforePrepending: box.preservePosition) { request in
            XCTAssertEqual(request["request"]["beforeSeq"].int, 211)
            return ["cursor": 240, "hasMore": true,
                    "records": .array((181...210).map { self.userRecord($0, "older") })]
        }

        let next = try XCTUnwrap(model.automaticHistoryPage)
        XCTAssertEqual(next.before, 181)
        XCTAssertFalse(box.canLoadOlder(original, in: model))
        sentinel.bind(to: box, page: next)
        XCTAssertTrue(box.restoring)
        await flush()
        XCTAssertNil(box.historyOffer)
        oldRow.frame.origin.y += 5220
        scroll.contentSize.height += 5244 // Includes 24 pt of streaming below the old row.
        await flush()
        await flush()
        XCTAssertFalse(box.restoring)
        XCTAssertEqual(scroll.contentOffset.y, 5220, accuracy: 0.5)
        XCTAssertNil(box.historyOffer)

        // [20,56] intersects the whole window at offset 55 but not the
        // inset-adjusted viewport. Going to 0 must wake a genuinely new offer.
        scroll.contentInset.top = 10
        for start in [CGFloat(5220), CGFloat(80)] {
            scroll.contentOffset.y = start
            await flush()
            XCTAssertNil(box.historyOffer)
            scroll.contentOffset.y = 55
            await flush()
            XCTAssertNil(box.historyOffer)
            scroll.contentOffset.y = 0
            await flush()
            let visible = try XCTUnwrap(box.historyOffer)
            XCTAssertEqual(visible.page, next)
            XCTAssertTrue(box.canLoadOlder(visible, in: model))
            scroll.contentOffset.y = 12
            await flush()
            XCTAssertEqual(box.historyOffer, visible, "Moving within the clip must not reset the debounce")
        }
        scroll.contentOffset.y = 55
        await flush()
        XCTAssertNil(box.historyOffer)
        scroll.contentInset.top = 0
        await flush()
        let partial = try XCTUnwrap(box.historyOffer)
        XCTAssertTrue(box.canLoadOlder(partial, in: model), "Visible by one point")
        scroll.contentOffset.y = 56
        scroll.contentOffset.y = 55
        await flush()
        XCTAssertNotNil(box.historyOffer)
        XCTAssertNotEqual(box.historyOffer, partial)
        XCTAssertFalse(box.canLoadOlder(partial, in: model), "A queued task cannot reuse a later edge")
        sentinel.removeFromSuperview()
        await flush()
        XCTAssertNil(box.historyOffer)
    }

    @MainActor
    func testAutomaticPageIsBoundToOwnerSnapshotAndOldestEventNotLiveTail() async throws {
        let app = AppModel(launchURL: try XCTUnwrap(URL(string: "http://127.0.0.1:1")))
        let model = SessionModel(sessionId: "history-fixture", app: app)
        let other = SessionModel(sessionId: "other", app: app)
        let snapshot: JSON = ["type": "snapshot", "cursor": 42, "hasMore": true,
                              "records": .array([userRecord(20, "same")])]
        model.apply(snapshot)
        other.apply(snapshot)
        let first = try XCTUnwrap(model.automaticHistoryPage)
        XCTAssertNotEqual(model.automaticHistoryPage, other.automaticHistoryPage)
        model.apply(snapshot)
        let current = try XCTUnwrap(model.automaticHistoryPage)
        XCTAssertNotEqual(first, current)
        model.apply(["type": "event", "event": userRecord(43, "live")["event"]])
        XCTAssertEqual(model.automaticHistoryPage, current)
        // An event-only page can leave the same first visible row. A visible
        // spinner must still be able to fetch the following, terminal page.
        await model.loadOlder { _ in self.reply([19], cursor: 43, more: true) }
        XCTAssertEqual(model.automaticHistoryPage?.before, 19)
        XCTAssertNotEqual(model.automaticHistoryPage, current)
        await model.loadOlder { _ in self.reply([], cursor: 43) }
        XCTAssertNil(model.automaticHistoryPage)
        other.stop()
        XCTAssertNil(other.automaticHistoryPage)
    }

    private func reply(_ sequences: [Int], cursor: Int = 42, more: Bool = false) -> JSON {
        ["cursor": .number(Double(cursor)), "hasMore": .bool(more), "records": .array(sequences.map {
            ["event": ["type": "tool/result", "seq": .number(Double($0))]]
        })]
    }

    func testPinnedCutAndChronologicalRecords() {
        let page = SessionHistoryPage(reply([3, 8, 19], more: true), before: 20, through: 42)
        XCTAssertEqual(page?.events.map { $0["seq"].int ?? -1 }, [3, 8, 19])
        XCTAssertEqual(page?.hasMore, true)
        XCTAssertNil(SessionHistoryPage(reply([19], cursor: 43), before: 20, through: 42))
    }

    func testMalformedPagesCannotAdvanceOrMarkHistoryExhausted() {
        for invalid in [[8, 8], [9, 8], [8, 20], [-1, 19]] {
            XCTAssertNil(SessionHistoryPage(reply(invalid), before: 20, through: 42))
        }
        XCTAssertNil(SessionHistoryPage(reply([], more: true), before: 20, through: 42))
        XCTAssertEqual(SessionHistoryPage(reply([]), before: 0, through: 42)?.hasMore, false)
    }
}
