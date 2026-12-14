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
        let end = point(points[2])
        // Short press in the left margin; hold at the end to avoid inertial scrolling
        // through the 650 ms page response. Stop as soon as the upper edge is reached.
        for _ in 0..<28 {
            guard (meter.value as? String)?.hasPrefix("ready|") == true else { break }
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.18)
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
