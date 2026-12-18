import UIKit
import WebKit
import XCTest
@testable import DshIOS

final class FireflyStabilityTests: XCTestCase {
    func testQuizReviewIntervalKeepsSubHourRatingsReadable() {
        XCTAssertEqual(QuizText.reviewInterval(10.0 / 1_440.0), String(localized: "约 \(10) 分钟后"))
        XCTAssertEqual(QuizText.reviewInterval(1.0 / 24.0), String(localized: "约 \(1) 小时后"))
        XCTAssertEqual(QuizText.reviewInterval(3), String(localized: "\(3) 天后"))
    }

    func testQuizWriteGateRejectsOverlapAndAllowsNextIntent() {
        var gate = QuizWriteGate()
        XCTAssertFalse(gate.isBusy)
        XCTAssertTrue(gate.begin())
        XCTAssertTrue(gate.isBusy)
        // A queued tap on any other write action cannot start another request.
        XCTAssertFalse(gate.begin())
        XCTAssertTrue(gate.isBusy)
        gate.finish()
        XCTAssertFalse(gate.isBusy)
        XCTAssertTrue(gate.begin()) // An intentional next action still works.
        gate.finish()
        XCTAssertFalse(gate.isBusy)
    }

    @MainActor
    func testLegacyGenUIGridFormatsFiniteNumbersWithoutTrapping() throws {
        let fixture = try XCTUnwrap(LegacyLayout.parse(#"{"componentName":"TinyGrid","props":{"data":[{"value":1e20}]}}"#))
        let recovered = try XCTUnwrap(fixture["props"]["data"].array.first)
        XCTAssertEqual(LegacyLayout.gridCellText(recovered["value"]), String(1e20))
        XCTAssertEqual(LegacyLayout.gridCellText(.number(-1e20)), String(-1e20))
        XCTAssertEqual(LegacyLayout.gridCellText(.number(42)), "42")
        XCTAssertEqual(LegacyLayout.gridCellText(.number(2.5)), "2.5")
        XCTAssertEqual(LegacyLayout.gridCellText(.string("已有文字")), "已有文字")
    }

    @MainActor
    func testLegacyChartBoundsRecoverFromReversedAndFlatAxes() {
        let reversed = LegacyLayout.chartYDomain(lower: 10, upper: 1, values: [2, 4])
        XCTAssertLessThan(reversed.lowerBound, reversed.upperBound)
        XCTAssertEqual(reversed.lowerBound, 1)
        XCTAssertEqual(reversed.upperBound, 10)
        let flat = LegacyLayout.chartYDomain(lower: 5, upper: 5, values: [5])
        XCTAssertLessThan(flat.lowerBound, 5)
        XCTAssertGreaterThan(flat.upperBound, 5)
        let missing = LegacyLayout.chartYDomain(lower: nil, upper: nil, values: [.infinity, -.infinity])
        XCTAssertEqual(missing, 0...1)
    }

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
        page.attachIfDetached()
        let window = try XCTUnwrap(view.window)
        XCTAssertFalse(page.onScreen)
        let clock = ContinuousClock()
        #if DEBUG && targetEnvironment(simulator)
        // Main-actor, bounded history of native state; no extra I/O or page JavaScript at the gate.
        let traceOrigin = clock.now
        var nativeEvents: [(Duration, String, ObjectIdentifier?, Bool, Bool, Bool)] = []
        var omittedEvents = 0
        func trace(_ event: String, _ navigation: WKNavigation? = nil) {
            guard nativeEvents.count < 32 else { omittedEvents += 1; return }
            nativeEvents.append((traceOrigin.duration(to: clock.now), event, navigation.map { ObjectIdentifier($0) },
                                 view.isLoading, view.url != nil, view.title == "Local capture"))
        }
        page.testNavigationMilestone = { event, navigation in trace(event, navigation) }
        defer { page.testNavigationMilestone = nil }
        #endif
        let loadStarted = clock.now
        let loadWall = Date().timeIntervalSince1970 * 1000
        let fixtureNavigation = view.loadHTMLString("<title>Local capture</title><h1>Firefly</h1>", baseURL: origin)
        let deadline = Date().addingTimeInterval(8)
        let loadReturned = clock.now
        var lastPoll = loadReturned
        var maxPollGap: Duration = .zero
        var polls = 0
        while (view.isLoading || view.url == nil || view.title != "Local capture") && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            let sampled = clock.now
            maxPollGap = max(maxPollGap, lastPoll.duration(to: sampled))
            lastPoll = sampled
            polls += 1
        }
        let gateSample = clock.now
        let gateWall = Date().timeIntervalSince1970 * 1000
        let nativeTitleReady = view.title == "Local capture"
        // Freeze the native sample before XCTest records/symbolicates the assertion.
        let gateNative = nativeTitleReady ? "" : "loading=\(view.isLoading),hasURL=\(view.url != nil),appLoading=\(page.loading),appTitleMatches=\(page.title == "Local capture"),parked=\(view.superview === window),windowHidden=\(window.isHidden),sceneState=\(window.windowScene?.activationState.rawValue ?? -1)"
        XCTAssertEqual(view.title, "Local capture")
        #if DEBUG && targetEnvironment(simulator)
        let fixtureID = fixtureNavigation.map { ObjectIdentifier($0) }
        page.testNavigationMilestone = nil
        if !nativeTitleReady {
            let gateOffset = traceOrigin.duration(to: gateSample)
            let records = nativeEvents.map { time, event, navigation, loading, hasURL, titleMatches in
                let owner = navigation.map { $0 == fixtureID ? "fixture" : "other" } ?? "unknown"
                return "\(event)@\(time),beforeGate=\(time <= gateOffset),nav=\(owner),loading=\(loading),url=\(hasURL),titleMatches=\(titleMatches)"
            }
            print("WebKit native milestones: gate=\(gateOffset),omitted=\(omittedEvents) [\(records.joined(separator: "; "))]")
        }
        #else
        _ = fixtureNavigation
        #endif
        if !nativeTitleReady {
            // Failure-only diagnostics. Keep the original title gate and all capture assertions.
            // No network or user data: this page contains only the synthetic fixture above.
            let loading = view.isLoading
            let hasURL = view.url != nil
            let appLoading = page.loading
            let appTitleMatches = page.title == "Local capture"
            let stillParked = view.superview === window
            let pageError = page.loadFailure.map { "\($0.domain):\($0.code)" } ?? "none"
            let dom: String
            let probeStarted = clock.now
            let probeSentWall = Date().timeIntervalSince1970 * 1000
            do {
                let body = """
                    const nav = performance.getEntriesByType('navigation')[0];
                    return JSON.stringify({
                        timeOriginMs: performance.timeOrigin,
                        nowMs: performance.now(),
                        domInteractiveMs: nav?.domInteractive ?? null,
                        domContentLoadedEndMs: nav?.domContentLoadedEventEnd ?? null,
                        domCompleteMs: nav?.domComplete ?? null,
                        loadEndMs: nav?.loadEventEnd ?? null,
                        visibility: document.visibilityState,
                        readyState: document.readyState,
                        titleMatchesFixture: document.title === 'Local capture',
                        headingMatchesFixture: document.querySelector('h1')?.textContent === 'Firefly'
                    })
                    """
                dom = try await page.run(body, in: .page, timeout: 2) as? String ?? "no DOM result"
            } catch {
                dom = "DOM probe returned \(type(of: error))"
            }
            let probeReturned = clock.now
            let probeReturnedWall = Date().timeIntervalSince1970 * 1000
            print("WebKit native after DOM probe: loading=\(view.isLoading),nativeTitleMatches=\(view.title == "Local capture"),appTitleMatches=\(page.title == "Local capture")")
            // Wall correlates WebKit navigation timings with the app's monotonic samples.
            // Do not interpret missing timing entries or a cross-clock mismatch as success.
            print("WebKit fixture clocks: loadWallMs=\(loadWall) gateWallMs=\(gateWall) gateDeadlineWallMs=\(deadline.timeIntervalSince1970 * 1000) loadReturnElapsed=\(loadStarted.duration(to: loadReturned)) gateElapsed=\(loadStarted.duration(to: gateSample)) polls=\(polls) maxPollGap=\(maxPollGap) lastPollElapsed=\(loadStarted.duration(to: lastPoll)) probeSentWallMs=\(probeSentWall) probeReturnedWallMs=\(probeReturnedWall) probeSentElapsed=\(loadStarted.duration(to: probeStarted)) probeReturnedElapsed=\(loadStarted.duration(to: probeReturned)) gateNative={\(gateNative)}")
            print("WebKit fixture diagnostics: nativeLoading=\(loading) nativeHasURL=\(hasURL) appLoading=\(appLoading) appTitleMatches=\(appTitleMatches) parked=\(stillParked) loadError=\(pageError) DOM=\(dom)")
        }
        func assertImage(_ reply: [String: Any]) throws {
            let image = try XCTUnwrap(reply["image"] as? [String: String])
            XCTAssertEqual(image["mediaType"], "image/jpeg")
            let bytes = try XCTUnwrap(Data(base64Encoded: image["data"] ?? ""))
            XCTAssertNotNil(UIImage(data: bytes))
        }
        try assertImage(try await page.agentScreenshot())
        if !nativeTitleReady {
            print("WebKit native after parked image: loading=\(view.isLoading),nativeTitleMatches=\(view.title == "Local capture"),appTitleMatches=\(page.title == "Local capture")")
        }
        container.frame = window.bounds
        window.addSubview(container)
        container.addSubview(view)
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
        if !nativeTitleReady {
            // Diagnostics only, after every existing assertion: compare the same HTML and
            // parked mount in the same process without Firefly delegates/scripts, not a retry.
            try await logBareWebKitControl(in: window, origin: origin, store: view.configuration.websiteDataStore)
        }
        // This local fixture has never shown browser-agent effects. Check the loaded bundle
        // in its actual content world, without warming this page before the title gate.
        container.addSubview(view)
        try await verifyBrowserMaskIsOnDemand(page)
    }

    @MainActor
    private func verifyBrowserMaskIsOnDemand(_ page: BrowserPage) async throws {
        let body = #"""
            const api = globalThis.__dshBrowser;
            if (!api) throw new Error('Browser controller was not installed');
            const selector = '#page-agent-runtime_simulator-mask';
            const mask = () => document.querySelector(selector);
            const shown = () => api.presence({ shown: true, action: null, done: false });
            const hidden = () => api.presence({ shown: false, action: null, done: false });
            const emptyOnLoad = !mask();
            await hidden();
            const state = await api.read();
            const emptyAfterRead = !mask() && state != null;
            let glAttempts = 0;
            const original = HTMLCanvasElement.prototype.getContext;
            HTMLCanvasElement.prototype.getContext = function (kind, ...args) {
                if (kind === 'webgl2') glAttempts++;
                return Reflect.apply(original, this, [kind, ...args]);
            };
            try {
                const started = performance.now();
                await shown();
                const firstShowMs = performance.now() - started;
                const node = mask();
                if (!node) throw new Error('No action mask after explicit show');
                const firstVisible = getComputedStyle(node).display !== 'none'
                    && getComputedStyle(node).pointerEvents === 'none';
                await shown();
                const oneNode = mask() === node && document.querySelectorAll(selector).length === 1;
                await hidden();
                // The upstream fade-out ends when the visibility class is removed, not
                // when hide() returns. Wait on that event without altering the animation.
                if (getComputedStyle(node).display !== 'none') {
                    await new Promise(resolve => {
                        const observer = new MutationObserver(() => {
                            if (getComputedStyle(node).display === 'none') {
                                observer.disconnect();
                                resolve();
                            }
                        });
                        observer.observe(node, { attributes: true, attributeFilter: ['class'] });
                    });
                }
                const hiddenAfterFade = getComputedStyle(node).display === 'none';
                await shown();
                const restored = mask() === node && getComputedStyle(node).display !== 'none';
                await hidden();
                return JSON.stringify({ emptyOnLoad, emptyAfterRead, firstVisible, oneNode, hiddenAfterFade,
                    restored, glAttempts, firstShowMs });
            } finally {
                HTMLCanvasElement.prototype.getContext = original;
            }
            """#
        let raw = try await page.run(body, in: BrowserPage.agentWorld, timeout: 8)
        let json = try XCTUnwrap(raw as? String)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        for flag in ["emptyOnLoad", "emptyAfterRead", "firstVisible", "oneNode", "hiddenAfterFade", "restored"] {
            XCTAssertEqual(report[flag] as? Bool, true, "Browser overlay \(flag): \(json)")
        }
        XCTAssertEqual(report["glAttempts"] as? Int, 1, "Browser overlay initializes graphics once: \(json)")
        print("WebKit on-demand overlay witness: \(json)")
    }

    @MainActor
    private func logBareWebKitControl(in window: UIWindow, origin: URL, store: WKWebsiteDataStore) async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let control = WKWebView(frame: window.bounds, configuration: configuration)
        window.insertSubview(control, at: 0)
        defer {
            control.stopLoading()
            control.removeFromSuperview()
        }
        control.loadHTMLString("<title>Local capture</title><h1>Firefly</h1>", baseURL: origin)
        let deadline = Date().addingTimeInterval(8)
        while (control.isLoading || control.url == nil || control.title != "Local capture") && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let titleMatches = control.title == "Local capture"
        let loading = control.isLoading
        let hasURL = control.url != nil
        let parked = control.superview === window
        print("Bare WebKit control: nativeLoading=\(loading) nativeHasURL=\(hasURL) nativeTitleMatches=\(titleMatches) parked=\(parked)")
    }
}
