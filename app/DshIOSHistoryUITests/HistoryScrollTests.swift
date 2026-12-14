#if DEBUG && targetEnvironment(simulator)
import XCTest

final class HistoryScrollTests: XCTestCase {
    @MainActor
    func testPrependWhileReadingLiveHistory() throws {
        continueAfterFailure = false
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
            guard let offer = meter.value as? String, offer.hasPrefix("ready|") else { break }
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
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.18)
            // Wait for a new event, never issue another gesture from an old offer.
            // If the native probe does not publish one, fail rather than extending the run.
            let suffix = ",\(pan)"
            if let latest = meter.value as? String, latest.hasPrefix("ready|"), latest.hasSuffix(suffix) {
                let predicate = NSPredicate(format: "NOT (value BEGINSWITH 'ready|') OR NOT (value ENDSWITH %@)", suffix)
                let changed = XCTNSPredicateExpectation(predicate: predicate, object: meter)
                let started = ProcessInfo.processInfo.systemUptime
                let waitResult: XCTWaiter.Result? = settlingBudget > 0
                    ? XCTWaiter.wait(for: [changed], timeout: settlingBudget)
                    : nil
                guard waitResult == .completed else {
                    let waitEnded = ProcessInfo.processInfo.systemUptime
                    let observed = meter.value as? String ?? "<not available>"
                    let readEnded = ProcessInfo.processInfo.systemUptime
                    return XCTFail("Drag produced no settled offer or page transition: sent=\(offer), beforeWait=\(latest), observed=\(observed), waitStarted=\(started), waitEnded=\(waitEnded), readEnded=\(readEnded), result=\(String(describing: waitResult)), budget=\(settlingBudget)")
                }
                settlingBudget -= ProcessInfo.processInfo.systemUptime - started
            }
        }
        _ = try wait("reading", timeout: 15)
        let bottom = app.buttons["回到底部"]
        XCTAssertTrue(bottom.waitForExistence(timeout: 5))
        XCTAssertTrue(bottom.isHittable)
        bottom.tap()
        _ = try wait("done", timeout: 15)
        finished = true
    }
}
#endif
