import UIKit
import WebKit
import XCTest
@testable import DshIOS

final class FireflyStabilityTests: XCTestCase {
    @MainActor
    func testReadinessRequiresMatchingSegmentIdentityAndToolScope() {
        let ready: JSON = [
            "ok": true, "persisted": true, "bound": true, "botId": "a", "sessionId": "a2",
            "runtimeState": "active", "liveLoaded": true, "liveEquipped": false,
            "identityReady": true, "scopeReady": true,
        ]
        func state(_ reply: JSON) -> FishBotBindings.SyncState {
            FishBotBindings.receiptState(reply, botId: "a", sessionId: "a2")
        }
        XCTAssertEqual(state(ready), .active)
        XCTAssertEqual(FishBotBindings.receiptState(ready, botId: "a", sessionId: "a1"), .failed)
        guard case .object(let fields) = ready else { return XCTFail() }
        for key in ["liveLoaded", "scopeReady", "identityReady"] {
            var incomplete = fields
            incomplete[key] = false
            XCTAssertEqual(state(.object(incomplete)), .pending)
        }
        var failed = fields
        failed["runtimeState"] = "degraded"
        XCTAssertEqual(state(.object(failed)), .degraded)
        failed["persisted"] = false
        XCTAssertEqual(state(.object(failed)), .failed)
    }

    @MainActor
    func testCardSliderUsesMinimumAndContinuousInputsRecompute() {
        XCTAssertEqual(BotViewBody.steppedValue(3, low: 1, high: 9, step: 2), 3)
        XCTAssertEqual(BotViewBody.steppedValue(1.25, low: 0, high: 9, step: nil), 1.25)
        for quantity in [5, 6] {
            let scope = ViewFormula.Scope(inputs: ["price": 20, "qty": .number(Double(quantity))], lets: .null)
            XCTAssertEqual(BotViewBody.number(["=": "price * qty"], scope), Double(20 * quantity))
        }
    }

    @MainActor
    func testTimeoutCancellationLateCallbacksAndFreshRequest() async throws {
        let slow = BrowserCapture<Int>()
        var late: (@MainActor (Result<Int, Error>) -> Void)?
        do {
            _ = try await slow.run(timeout: .milliseconds(25), message: "deadline") { late = $0 }
            XCTFail("A missing callback must time out")
        } catch let failure as BrowserAgentError {
            XCTAssertEqual(failure.message, "deadline")
        }
        XCTAssertNotNil(late)
        late?(.success(7))
        let request = BrowserCapture<Int>()
        let cancelled = Task { @MainActor in
            try await request.run(timeout: .seconds(2), message: "unexpected timeout") { _ in }
        }
        await Task.yield()
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled request returned a result")
        } catch is CancellationError {}
        request.finish(.success(21))
        let next = BrowserCapture<Int>()
        let value = try await next.run(timeout: .seconds(1), message: "deadline") { finish in
            late?(.success(5))
            finish(.success(42))
            finish(.success(99))
        }
        XCTAssertEqual(value, 42)
    }

    @MainActor
    func testWebKitParkedVisibleRemountedAndFailedNavigation() async throws {
        let origin = try XCTUnwrap(URL(string: "https://fixture.invalid/"))
        let page = BrowserPage(origin: origin, browser: nil)
        let view = page.webView
        let container = UIView()
        defer { page.close(); container.removeFromSuperview() }
        if let arm = ProcessInfo.processInfo.environment["FIREFLY_WEBKIT_STARTUP_ARM"] {
            print("Fixture test arm: \(arm)")
        }
        let start = ProcessInfo.processInfo.systemUptime
        page.pairedFixtureEvent = { [weak page] event in
            guard let page else { return }
            let web = page.webView
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            print("Fixture timeline: +\(ms)ms \(event) nativeLoading=\(web.isLoading) nativeURL=\(web.url != nil) nativeTitle=\(web.title == "Local capture") appLoading=\(page.loading) appTitle=\(page.title == "Local capture") mounted=\(web.window != nil) visible=\(page.onScreen)")
        }
        page.attachIfDetached()
        page.pairedFixtureEvent?("parked")
        let window = try XCTUnwrap(view.window)
        XCTAssertFalse(page.onScreen)
        view.loadHTMLString("<title>Local capture</title><h1>Firefly</h1>", baseURL: origin)
        let deadline = Date().addingTimeInterval(8)
        while (view.isLoading || view.url == nil || view.title != "Local capture") && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        page.pairedFixtureEvent?("titleGate")
        XCTAssertEqual(view.title, "Local capture")
        if view.title != "Local capture" {
            // Failure-only diagnostics. Keep the original title gate and all capture assertions.
            // No network or user data: this page contains only the synthetic fixture above.
            let loading = view.isLoading
            let hasURL = view.url != nil
            let pageError = page.loadFailure.map { "\($0.domain):\($0.code)" } ?? "none"
            let dom: String
            do {
                let body = """
                    return JSON.stringify({
                        readyState: document.readyState,
                        titleMatchesFixture: document.title === 'Local capture',
                        headingMatchesFixture: document.querySelector('h1')?.textContent === 'Firefly'
                    })
                    """
                dom = try await page.run(body, in: .page, timeout: 2) as? String ?? "no DOM result"
            } catch {
                dom = "DOM probe returned \(type(of: error))"
            }
            print("WebKit fixture diagnostics: nativeLoading=\(loading) nativeHasURL=\(hasURL) loadError=\(pageError) DOM=\(dom)")
        }
        func assertImage(_ reply: [String: Any]) throws {
            let image = try XCTUnwrap(reply["image"] as? [String: String])
            XCTAssertEqual(image["mediaType"], "image/jpeg")
            let bytes = try XCTUnwrap(Data(base64Encoded: image["data"] ?? ""))
            XCTAssertNotNil(UIImage(data: bytes))
        }
        try assertImage(try await page.agentScreenshot())
        container.frame = window.bounds
        window.addSubview(container)
        container.addSubview(view)
        page.pairedFixtureEvent?("remounted")
        XCTAssertTrue(page.onScreen)
        try assertImage(try await page.agentScreenshot())
        let full = try await page.agentFullPageScreenshot()
        XCTAssertEqual(full["rendering"] as? String, "WebKit PDF rasterization")
        do {
            let _: Int = try await page.capturePage("test") { finish in
                window.insertSubview(view, at: 0)
                finish(.success(1))
            }
            XCTFail("A reparented tab must discard a stale screenshot")
        } catch let failure as BrowserAgentError {
            XCTAssertTrue(failure.message.contains("visibility changed"))
        }
        XCTAssertNil(page.abortCapture)
        try assertImage(try await page.agentScreenshot())
        page.webView(view, didFailProvisionalNavigation: nil, withError: URLError(.notConnectedToInternet))
        do {
            _ = try await page.agentScreenshot()
            XCTFail("A failed navigation should give a useful diagnostic")
        } catch let failure as BrowserAgentError {
            XCTAssertTrue(failure.message.contains("load failed"))
        }
    }
}
