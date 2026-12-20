#if DEBUG && targetEnvironment(simulator)
import Darwin
import XCTest

final class HistoryScrollTests: XCTestCase {
    @MainActor
    func testPrependWhileReadingLiveHistory() throws {
        continueAfterFailure = false
        verifyShortHistoryWait()
        let app = XCUIApplication()
        let run = UUID().uuidString
        app.launchArguments = ["-dshOpen", "historyprobe", "-dsh.lastPlace", "sessions",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["FIREFLY_HISTORY_RUN"] = run
        app.launch()
        var finished = false
        defer {
            if !finished {
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = "history-diagnostic"
                shot.lifetime = .keepAlways
                add(shot)
            }
            app.terminate()
        }
        let meter = app.descendants(matching: .any)["Firefly.History." + run]
        XCTAssertTrue(meter.waitForExistence(timeout: 60), "Conversation did not mount")

        func wait(_ state: String, timeout: TimeInterval) throws -> String {
            let predicate = NSPredicate(format: "value BEGINSWITH %@ OR value BEGINSWITH 'failed|'", state + "|")
            let ready = XCTNSPredicateExpectation(predicate: predicate, object: meter)
            let result = XCTWaiter.wait(for: [ready], timeout: timeout)
            let report = try XCTUnwrap(meter.value as? String)
            XCTAssertEqual(result, .completed, "Wanted \(state): \(report)")
            XCTAssertTrue(report.hasPrefix(state + "|"), report)
            let record = XCTAttachment(string: report)
            record.name = "history-\(state)"
            record.lifetime = .keepAlways
            add(record)
            let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screen.name = "history-\(state)-screen"
            screen.lifetime = .keepAlways
            add(screen)
            return report
        }

        let ready = try wait("ready", timeout: 45)
        let points = ready.components(separatedBy: "|")[1].split(separator: ",").compactMap { Double($0) }
        guard points.count == 3 else { return XCTFail("Missing viewport: \(ready)") }
        let frame = app.frame
        func point(_ y: Double) -> XCUICoordinate {
            let location = CGPoint(x: points[0], y: y)
            XCTAssertTrue(frame.contains(location))
            return app.coordinate(withNormalizedOffset: CGVector(dx: (location.x - frame.minX) / frame.width,
                                                                dy: (location.y - frame.minY) / frame.height))
        }
        XCTAssertGreaterThan(points[2] - points[1], 100)
        let start = point(points[1])
        var priorPan = -1
        var settlingBudget: TimeInterval = 2
        // Do not drag a full viewport through the top. Aim within the real 36 pt
        // loading row, leaving room for the recognizer's movement threshold.
        for _ in 0..<28 {
            guard let offer = meter.value as? String else { return XCTFail("Missing history probe") }
            if offer.hasPrefix("failed|") { return XCTFail(offer) }
            guard offer.hasPrefix("ready|") else {
                guard Self.advanced(offer, after: priorPan) else { return XCTFail("Invalid transition: \(offer)") }
                break
            }
            let parts = offer.components(separatedBy: "|")
            guard parts.count == 3 else { return XCTFail("Missing drag offer: \(offer)") }
            let fields = parts[2].components(separatedBy: ",")
            guard fields.count == 2, let remaining = Double(fields[0]), remaining.isFinite,
                  let pan = Int(fields[1]), pan > priorPan else { return XCTFail("Invalid or stale drag offer: \(offer)") }
            guard remaining > 36 else { break }
            let travel = min(points[2] - points[1], remaining > 128 ? remaining / 2 : remaining - 12)
            let end = point(points[1] + travel)
            priorPan = pan
            let sent = XCTAttachment(string: "uptime=\(ProcessInfo.processInfo.systemUptime),pan=\(pan),x=\(points[0]),start=\(points[1]),end=\(points[1] + travel),budget=\(settlingBudget)")
            sent.name = "history-input-\(pan)"
            sent.lifetime = .keepAlways
            add(sent)
            // Subscribe before the real drag. A remote AX snapshot can still
            // describe the old pan even after the app has published the next one.
            let event = "Firefly.History.\(run).advance.\(pan + 1)"
            let signal = DispatchSemaphore(value: 0)
            var token: Int32 = -1
            guard notify_register_dispatch(event, &token, DispatchQueue.global(), { @Sendable _ in
                _ = signal.signal()
            }) == 0 else { return XCTFail("Could not observe pan \(pan + 1)") }
            defer { _ = notify_cancel(token) }
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.18)
            // Wait for a new event, never issue another gesture from an old offer.
            // If the native probe does not publish one, fail rather than extending the run.
            let latest = meter.value as? String ?? "<not available>"
            if Self.advanced(latest, after: pan) {
                if latest.hasPrefix("failed|") { return XCTFail(latest) }
                continue
            }
            let started = ProcessInfo.processInfo.systemUptime
            // The signal has no coordinates. The next iteration must still
            // obtain a newer, valid AX offer before it can issue another drag.
            let sample = Self.readAdvance(deadline: started + settlingBudget,
                                         now: { ProcessInfo.processInfo.systemUptime },
                                         read: { signal.wait(timeout: .now()) == .success ? true : nil },
                                         yieldFor: { RunLoop.current.run(until: Date(timeIntervalSinceNow: $0)) })
            let waitEnded = ProcessInfo.processInfo.systemUptime
            guard sample.value == true else {
                let observed = meter.value as? String ?? "<not available>"
                let readEnded = ProcessInfo.processInfo.systemUptime
                return XCTFail("Drag produced no settled offer or page transition: sent=\(offer), beforeWait=\(latest), observed=\(observed), waitStarted=\(started), waitEnded=\(waitEnded), readEnded=\(readEnded), samples=\(sample.reads), budget=\(settlingBudget)")
            }
            settlingBudget -= waitEnded - started
        }
        _ = try wait("reading", timeout: 15)
        let bottom = app.buttons["回到底部"]
        XCTAssertTrue(bottom.waitForExistence(timeout: 5))
        XCTAssertTrue(bottom.isHittable)
        bottom.tap()
        _ = try wait("done", timeout: 15)
        finished = true
    }

    private static func advanced(_ value: String, after pan: Int) -> Bool {
        let parts = value.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        switch parts[0] {
        case "ready":
            let fields = parts[2].split(separator: ",")
            guard fields.count == 2, let next = Int(fields[1]) else { return false }
            return next > pan
        case "top", "inserting", "reading", "failed":
            return true
        default:
            return false
        }
    }

    // Sample immediately. Never accept an event observed after the shared deadline.
    private static func readAdvance<Value>(
        deadline: TimeInterval, now: () -> TimeInterval,
        read: () -> Value?, yieldFor: (TimeInterval) -> Void
    ) -> (value: Value?, reads: Int) {
        var reads = 0
        while now() < deadline {
            let value = read()
            reads += 1
            let observedAt = now()
            guard observedAt <= deadline else { break }
            if let value { return (value, reads) }
            let remaining = deadline - observedAt
            guard remaining > 0 else { break }
            yieldFor(min(remaining, 0.05))
        }
        return (nil, reads)
    }

    private func verifyShortHistoryWait() {
        func read(delay: TimeInterval, value: String?, deadline: TimeInterval = 0.34) -> (value: String?, reads: Int) {
            var now = 0.0
            return Self.readAdvance(deadline: deadline, now: { now }, read: {
                now += delay
                guard let value, Self.advanced(value, after: 4) else { return nil }
                return value
            }, yieldFor: { now += $0 })
        }
        XCTAssertEqual(read(delay: 0.28, value: "ready|1,2,3|40,5").value, "ready|1,2,3|40,5")
        XCTAssertNil(read(delay: 0.35, value: "ready|1,2,3|40,5").value)
        XCTAssertNil(read(delay: 0.10, value: "ready|1,2,3|40,4").value)
        XCTAssertNil(read(delay: 0.10, value: "unexpected||").value)
        XCTAssertNil(read(delay: 0.10, value: nil).value)
        XCTAssertEqual(read(delay: 0.10, value: "inserting||").reads, 1)
        XCTAssertNil(read(delay: 0.926, value: "ready|1,2,3|2291,5", deadline: 0.626).value)
        let queued = DispatchSemaphore(value: 0)
        queued.signal()
        func poll() -> (value: Bool?, reads: Int) {
            var clock = 0.0
            return Self.readAdvance(deadline: 0.626, now: { clock }, read: {
                queued.wait(timeout: .now()) == .success ? true : nil
            }, yieldFor: { clock += $0 })
        }
        let event = poll()
        XCTAssertEqual(event.value, true)
        XCTAssertEqual(event.reads, 1)
        XCTAssertNil(poll().value, "A consumed event cannot acknowledge another drag")
    }
}
#endif
