import UIKit
import WebKit
import XCTest
@testable import DshIOS

/// Installed only for the isolated diagnostic run, never a release gate.
final class FireflyWebKitOrderDiagnostics: XCTestCase {
    @MainActor
    func testCounterbalancedStartup() async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let arm = try XCTUnwrap(ProcessInfo.processInfo.environment["FIREFLY_WEBKIT_ORDER"])
        guard arm == "app-first" || arm == "bare-first" else {
            XCTFail("Unknown diagnostic order")
            return
        }
        let origin = try XCTUnwrap(URL(string: "https://fixture.invalid/"))
        let trace = OrderTrace(arm: arm, epoch: started)
        var probes: [OrderProbe] = []
        defer {
            for probe in probes { probe.close() }
            let lines = trace.entries.joined(separator: "\n") + "\n"
            print(lines)
            let attachment = XCTAttachment(string: lines)
            attachment.name = "Firefly-WebKit-order-" + arm
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        trace.add("start wallMs=\(Int(Date().timeIntervalSince1970 * 1000))")
        let order = arm == "app-first" ? ["app", "bare"] : ["bare", "app"]
        // Keep the first view mounted. Late KVO events remain observable,
        // but they cannot change the first result. No JS probes until both gates.
        for (slot, kind) in order.enumerated() {
            let probe = try OrderProbe(kind: kind, slot: slot, origin: origin, trace: trace)
            probes.append(probe)
            try await probe.measure(origin)
        }
        trace.add("gates-frozen")
        for probe in probes { await probe.inspectAfterGates() }
        for probe in probes { probe.record("final") }
        let first = probes[0], second = probes[1]
        XCTAssertTrue(first.window === second.window, "Mount points differ within the arm")
        let storeID = try XCTUnwrap(BrowserPage.store.identifier)
        XCTAssertEqual(first.view.configuration.websiteDataStore.identifier, storeID)
        XCTAssertEqual(second.view.configuration.websiteDataStore.identifier, storeID)
        for probe in probes {
            // Assert frozen values, not a later recovery. A failed assertion may
            // synchronously symbolicate for seconds; do it after both intervals.
            XCTAssertEqual(probe.titleAtGate, "Local capture", probe.label)
            XCTAssertTrue(probe.validMountAtGate, probe.label + ": not foreground parked")
        }
    }
}

@MainActor
private final class OrderTrace {
    let arm: String
    let epoch: TimeInterval
    var entries: [String] = []
    init(arm: String, epoch: TimeInterval) { self.arm = arm; self.epoch = epoch }

    func add(_ line: String) {
        let ms = Int((ProcessInfo.processInfo.systemUptime - epoch) * 1000)
        entries.append("WKORDER arm=\(arm) ms=\(ms) " + line)
    }
}

@MainActor
private final class OrderProbe {
    let label: String
    let page: BrowserPage?
    let view: WKWebView
    let window: UIWindow
    private let trace: OrderTrace
    private var observations: [NSKeyValueObservation] = []
    private var loadStart: TimeInterval?
    private(set) var titleAtGate: String?
    private(set) var validMountAtGate = false

    init(kind: String, slot: Int, origin: URL, trace: OrderTrace) throws {
        self.trace = trace
        label = "slot=\(slot) kind=\(kind)"
        trace.add("slot=\(slot) kind=\(kind) event=create")
        if kind == "app" {
            let app = BrowserPage(origin: origin, browser: nil)
            page = app
            view = app.webView
            app.attachIfDetached()
            window = try XCTUnwrap(app.webView.window)
        } else {
            // Same named store and frame sequence. No delegate, scripts or
            // user-agent overrides on the bare side. No warm-up URL on either side.
            let config = WKWebViewConfiguration()
            config.websiteDataStore = BrowserPage.store
            let bare = WKWebView(frame: .zero, configuration: config)
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let windows = scenes.filter { $0.activationState == .foregroundActive }
                .flatMap(\.windows).filter { !$0.isHidden }
            let fallback = scenes.flatMap(\.windows)
            let host = try XCTUnwrap(windows.first(where: \.isKeyWindow) ?? windows.first
                ?? fallback.first(where: \.isKeyWindow) ?? fallback.first)
            bare.frame = host.bounds
            host.insertSubview(bare, at: 0)
            page = nil
            view = bare
            window = host
        }
        page?.orderFixtureEvent = { [weak self] name in self?.record(name) }
        observations = [
            view.observe(\.title) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.record("native.title") }
            },
            view.observe(\.url) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.record("native.url") }
            },
            view.observe(\.isLoading) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.record("native.loading") }
            }
        ]
        record("mounted", extra: "width=\(Int(view.bounds.width)) height=\(Int(view.bounds.height)) scripts=\(view.configuration.userContentController.userScripts.count)")
    }

    private var active: Bool {
        UIApplication.shared.applicationState == .active && window.windowScene?.activationState == .foregroundActive
    }

    private var parked: Bool { view.window === window && view.superview === window }

    func record(_ event: String, extra: String = "") {
        let since = loadStart.map { Int((ProcessInfo.processInfo.systemUptime - $0) * 1000) } ?? -1
        var state = "\(label) event=\(event) loadMs=\(since) nativeLoading=\(view.isLoading) url=\(view.url != nil) title=\(view.title == "Local capture")"
        state += " active=\(active) parked=\(parked)"
        if let page {
            state += " appLoading=\(page.loading) appTitle=\(page.title == "Local capture") loadError=\(page.loadFailure != nil)"
        }
        if !extra.isEmpty { state += " " + extra }
        trace.add(state)
    }

    func measure(_ origin: URL) async throws {
        record("willLoad")
        loadStart = ProcessInfo.processInfo.systemUptime
        view.loadHTMLString("<title>Local capture</title><h1>Firefly</h1>", baseURL: origin)
        let deadline = Date().addingTimeInterval(8)
        let gateStart = ProcessInfo.processInfo.systemUptime
        var previous = gateStart, maxGap = 0.0, polls = 0
        record("returned")
        while (view.isLoading || view.url == nil || view.title != "Local capture") && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            let now = ProcessInfo.processInfo.systemUptime
            maxGap = max(maxGap, now - previous)
            previous = now
            polls += 1
        }
        titleAtGate = view.title
        validMountAtGate = active && parked && !view.bounds.isEmpty && !window.isHidden
        let wait = Int((ProcessInfo.processInfo.systemUptime - gateStart) * 1000)
        record("gate", extra: "waitMs=\(wait) maxPollGapMs=\(Int(maxGap * 1000)) polls=\(polls) titleAtGate=\(titleAtGate == "Local capture")")
    }

    func inspectAfterGates() async {
        record("probeStart")
        let body = """
        return [document.readyState, document.title === 'Local capture',
                document.querySelector('h1')?.textContent === 'Firefly'].join(':')
        """
        let request = BrowserCapture<String>()
        do {
            let result = try await request.run(timeout: .seconds(2), message: "probe timeout") { finish in
                self.view.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
                    switch result {
                    case .success(let value): finish(.success(value as? String ?? "unavailable"))
                    case .failure(let error): finish(.failure(error))
                    }
                }
            }
            record("probeEnd", extra: "domCompleteAndMatches=\(result == "complete:true:true")")
        } catch {
            record("probeEnd", extra: "domUnavailable=true")
        }
    }

    func close() {
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        page?.orderFixtureEvent = nil
        if let page { page.close() }
        else { view.stopLoading(); view.removeFromSuperview() }
    }
}
