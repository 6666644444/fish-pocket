import CryptoKit
import UIKit
import WebKit
import XCTest
@testable import DshIOS

/// Installed only for the isolated diagnostic run, never a release gate.
final class FireflyWebKitOrderDiagnostics: XCTestCase {
    @MainActor
    func testCounterbalancedStartup() async throws {
        FileHandle.standardError.write(Data("WKPHASE entered\n".utf8))
        let started = ProcessInfo.processInfo.systemUptime
        let supplied = ProcessInfo.processInfo.environment["FIREFLY_WEBKIT_ORDER"]
        let arm = supplied == "eager-first" ? "eager-first" :
            (supplied == "lazy-first" ? "lazy-first" : "unknown")
        let trace = OrderTrace(arm: arm, epoch: started)
        var probes: [OrderProbe] = []
        defer {
            let lines = trace.entries.joined(separator: "\n") + "\n"
            print(lines)
            let attachment = XCTAttachment(string: lines)
            attachment.name = "Firefly-WebKit-order-" + arm
            attachment.lifetime = .keepAlways
            add(attachment)
            for probe in probes { probe.close() }
        }
        trace.phase("entry arm=\(arm) supplied=\(supplied != nil)")
        guard arm != "unknown" else { XCTFail("WKFIX invalid test arm"); return }
        let origin = try XCTUnwrap(URL(string: "https://fixture.invalid/"))
        trace.add("start wallMs=\(Int(Date().timeIntervalSince1970 * 1000))")
        let order = arm == "eager-first" ? ["eager", "lazy"] : ["lazy", "eager"]
        // Keep the first view mounted. Late KVO events remain observable,
        // but they cannot change the first result. No active JS queries until both gates.
        for (slot, kind) in order.enumerated() {
            let probe = try OrderProbe(kind: kind, slot: slot, origin: origin, trace: trace)
            probes.append(probe)
            try await probe.measure(origin)
        }
        trace.phase("gates-frozen")
        for probe in probes { await probe.inspectAfterGates() }
        for probe in probes { await probe.inspectOverlay() }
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
            XCTAssertTrue(probe.strictTitle, probe.label + ": native title not observed before 8s")
            XCTAssertTrue(probe.strictReady, probe.label + ": full native predicate not observed before 8s")
            XCTAssertTrue(probe.overlayOK, probe.label + ": overlay construction or activation unexpected")
        }
    }
}

@MainActor
private final class OrderTrace {
    let arm: String
    let epoch: TimeInterval
    var entries: [String] = []
    init(arm: String, epoch: TimeInterval) { self.arm = arm; self.epoch = epoch }

    /// Durable even if an exception aborts Swift before the defer. No script
    /// source, arbitrary environment value, page content or private path.
    private var phases: [String] = []
    func phase(_ line: String) {
        add("phase=" + line)
        let safe = "WKPHASE " + line
        phases.append(safe)
        FileHandle.standardError.write(Data((safe + "\n").utf8))
        let path = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("tmp/firefly-wk-setup.txt")
        try? Data((phases.joined(separator: "\n") + "\n").utf8).write(to: path, options: .atomic)
    }

    func add(_ line: String) {
        let ms = Int((ProcessInfo.processInfo.systemUptime - epoch) * 1000)
        entries.append("WKORDER arm=\(arm) ms=\(ms) " + line)
    }
}

/// Integer comparison; do not round a late callback down to the second.
/// The zero point is immediately after loadHTMLString returns, before the
/// legacy Date()+8 assignment. First native observations are irreversible.
private struct NativeWindow {
    static let budget: UInt64 = 8_000_000_000
    var origin: UInt64?
    private(set) var firstTitleNs: UInt64?
    private(set) var firstReadyNs: UInt64?

    mutating func note(matchingTitle: Bool, ready: Bool, at tick: UInt64) {
        guard let origin, tick >= origin, matchingTitle else { return }
        let elapsed = tick - origin
        if firstTitleNs == nil { firstTitleNs = elapsed }
        if ready, firstReadyNs == nil { firstReadyNs = elapsed }
    }

    var titleBeforeDeadline: Bool { (firstTitleNs ?? .max) < Self.budget }
    var readyBeforeDeadline: Bool { (firstReadyNs ?? .max) < Self.budget }
    var report: String {
        "firstTitleNs=\(firstTitleNs.map { String($0) } ?? "none") firstReadyNs=\(firstReadyNs.map { String($0) } ?? "none") titleUnder8=\(titleBeforeDeadline) readyUnder8=\(readyBeforeDeadline)"
    }
}

@MainActor
private final class OrderProbe {
    let label: String
    let page: BrowserPage
    let lazyMask: Bool
    private var observation = NativeWindow()
    private(set) var strictTitle = false
    private(set) var strictReady = false
    private(set) var overlayOK = false
    let view: WKWebView
    let window: UIWindow
    private let trace: OrderTrace
    private var observations: [NSKeyValueObservation] = []
    private var loadStart: TimeInterval?
    private(set) var titleAtGate: String?
    private(set) var validMountAtGate = false

    private static func digest(_ script: WKUserScript) -> String {
        SHA256.hash(data: Data(script.source.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// WKUserScript has no public contentWorld getter. Compare object identity
    /// against the originals, not just strings, so the bound worlds are kept.
    private static func checkGraph(_ controller: WKUserContentController, expected: [WKUserScript],
                                   primaryHash: String, name: String, trace: OrderTrace) throws {
        let scripts = controller.userScripts
        trace.phase("\(name) count=\(scripts.count)")
        guard scripts.count == 3 else { throw BrowserAgentError("WKFIX script count \(name)") }
        let hashes = [primaryHash, "4b1ea7e64d8da672e258e8a27a08fce3834ddc8f6ee96d8d6fa37f5b8c936baf",
                      "1175a061e9e0e50675198a1eb9730892e976c04883252d87bbc516167116f18b"]
        for i in 0..<3 {
            let script = scripts[i]
            let identity = script === expected[i]
            let timing = script.injectionTime == (i == 0 ? .atDocumentEnd : .atDocumentStart)
            let hash = digest(script)
            let matches = hash == hashes[i]
            let world = i == 2 ? "page" : "agent"
            trace.add("graph=\(name) index=\(i) bound=\(world) identity=\(identity) timing=\(timing) main=\(script.isForMainFrameOnly) sha256=\(hash)")
            guard identity, timing, script.isForMainFrameOnly, matches else {
                trace.phase("\(name) index=\(i) identity=\(identity) timing=\(timing) main=\(script.isForMainFrameOnly) hashOK=\(matches)")
                throw BrowserAgentError("WKFIX script binding \(name) index \(i)")
            }
        }
    }

    init(kind: String, slot: Int, origin: URL, trace: OrderTrace) throws {
        self.trace = trace
        label = "slot=\(slot) kind=\(kind)"
        trace.add("slot=\(slot) kind=\(kind) event=create")
        trace.phase("create slot=\(slot) kind=\(kind)")
        let app = BrowserPage(origin: origin, browser: nil)
        lazyMask = kind == "lazy"
        page = app
        view = app.webView
        let content = app.webView.configuration.userContentController
        let agent = BrowserPage.agentWorld
        let pageWorld = WKContentWorld.page
        let builtin = try XCTUnwrap(BrowserPage.controllerScript, "WKFIX missing controller")
        // Explicit, strongly held references. userScripts may wrap a live
        // WKNSArray even when obtained as a Swift Array. Never subscript that
        // collection after the content controller is mutated.
        let retained = [builtin, BrowserPage.desktopViewport, BrowserPage.logScript]
        try Self.checkGraph(content, expected: retained,
                            primaryHash: "46ed8383047f0c062a4b06dc2a36c0e028211a5b46580917bc376e17d351e6ee",
                            name: "original", trace: trace)
        let encoded = lazyMask ? "LAZY_PROBE_B64" : "EAGER_PROBE_B64"
        let hash = lazyMask ? "LAZY_PROBE_SHA256" : "EAGER_PROBE_SHA256"
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded), "WKFIX script encoding")
        let code = try XCTUnwrap(String(data: bytes, encoding: .utf8), "WKFIX script decoding")
        let probe = WKUserScript(source: code, injectionTime: .atDocumentEnd,
                                 forMainFrameOnly: true, in: agent)
        let old = content.userScripts
        let wrapper = old as NSArray
        trace.phase("preClear count=\(old.count) distinctWorlds=\(agent !== pageWorld)")
        guard agent !== pageWorld else { throw BrowserAgentError("WKFIX content worlds") }
        content.removeAllUserScripts()
        let empty = content.userScripts.count
        trace.phase("cleared count=\(empty) oldSwiftCount=\(old.count) oldObjCCount=\(wrapper.count)")
        guard empty == 0 else { throw BrowserAgentError("WKFIX script clear") }
        content.addUserScript(probe)
        trace.phase("firstAdded oldSwiftCount=\(old.count) oldObjCCount=\(wrapper.count)")
        content.addUserScript(retained[1])
        content.addUserScript(retained[2])
        try Self.checkGraph(content, expected: [probe, retained[1], retained[2]],
                            primaryHash: hash, name: "installed", trace: trace)
        withExtendedLifetime((retained, agent, pageWorld)) {}
        trace.phase("attaching slot=\(slot)")
        app.attachIfDetached()
        window = try XCTUnwrap(app.webView.window, "WKFIX missing parked window")
        trace.phase("attached slot=\(slot) parked=\(app.webView.superview === app.webView.window)")
        page.orderFixtureEvent = { [weak self] name in self?.record(name) }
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
        observeNative()
        let since = loadStart.map { Int((ProcessInfo.processInfo.systemUptime - $0) * 1000) } ?? -1
        var state = "\(label) event=\(event) loadMs=\(since) nativeLoading=\(view.isLoading) url=\(view.url != nil) title=\(view.title == "Local capture")"
        state += " active=\(active) parked=\(parked)"
        state += " appLoading=\(page.loading) appTitle=\(page.title == "Local capture") loadError=\(page.loadFailure != nil)"
        if !extra.isEmpty { state += " " + extra }
        trace.add(state)
    }

    private func observeNative() {
        let matches = view.title == "Local capture"
        let ready = matches && !view.isLoading && view.url != nil
        observation.note(matchingTitle: matches, ready: ready, at: DispatchTime.now().uptimeNanoseconds)
    }

    func measure(_ origin: URL) async throws {
        record("willLoad")
        loadStart = ProcessInfo.processInfo.systemUptime
        view.loadHTMLString("<title>Local capture</title><h1>Firefly</h1>", baseURL: origin)
        observation.origin = DispatchTime.now().uptimeNanoseconds
        let deadline = Date().addingTimeInterval(8)
        let gateStart = ProcessInfo.processInfo.systemUptime
        var previous = gateStart, maxGap = 0.0, lastGap = 0.0, polls = 0
        record("returned")
        while (view.isLoading || view.url == nil || view.title != "Local capture") && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            let now = ProcessInfo.processInfo.systemUptime
            lastGap = now - previous
            maxGap = max(maxGap, lastGap)
            previous = now
            polls += 1
            observeNative()
        }
        titleAtGate = view.title
        observeNative()
        strictTitle = observation.titleBeforeDeadline
        strictReady = observation.readyBeforeDeadline
        validMountAtGate = active && parked && !view.bounds.isEmpty && !window.isHidden
        let wait = Int((ProcessInfo.processInfo.systemUptime - gateStart) * 1000)
        record("gate", extra: "waitMs=\(wait) lastPollGapMs=\(Int(lastGap * 1000)) maxPollGapMs=\(Int(maxGap * 1000)) polls=\(polls) titleAtGate=\(titleAtGate == "Local capture") " + observation.report)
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

    // Only after both legacy gates and exact-window verdicts have been frozen.
    // All counters stay in the pinned agent world, never in the page world.
    func inspectOverlay() async {
        let script = """
        const q = globalThis.__fireflyMaskProbe;
        const api = globalThis.__dshBrowser;
        if (!q || !api) return null;
        const before = { ...q };
        const start = performance.now();
        await api.presence({shown:true, action:null, done:false});
        const firstShowMs = Math.round(performance.now() - start);
        await api.presence({shown:true, action:'click', done:false});
        const masks = document.querySelectorAll('#page-agent-runtime_simulator-mask').length;
        const visible = getComputedStyle(document.querySelector('#page-agent-runtime_simulator-mask')).display !== 'none';
        await api.presence({shown:false, action:null, done:false});
        return { initialMasks:before.masks, initialGL:before.gl, masks, visible:visible?1:0,
          ctorCalls:q.masks, glCalls:q.gl, glOK:q.glOK, firstShowMs,
          scriptMs:before.scriptMs, initialGLMs:before.glMs, initialCtorMs:before.ctorMs,
          finalGLMs:q.glMs, finalCtorMs:q.ctorMs };
        """
        do {
            guard let values = try await page.run(script, in: BrowserPage.agentWorld, timeout: 8) as? [String: NSNumber]
            else { record("maskUnavailable"); return }
            let keys = ["initialMasks", "initialGL", "masks", "visible", "ctorCalls", "glCalls", "glOK",
                        "firstShowMs", "scriptMs", "initialGLMs", "initialCtorMs", "finalGLMs", "finalCtorMs"]
            let data = keys.map { "\($0)=\(values[$0]?.intValue ?? -1)" }.joined(separator: " ")
            let initial = lazyMask ? 0 : 1
            // A GL-unavailable fallback can still give the user a working mask.
            // Report glOK separately; do not claim actual WebGL on that basis.
            overlayOK = keys.allSatisfy { values[$0] != nil }
                && values["initialMasks"]?.intValue == initial
                && values["initialGL"]?.intValue == initial
                && values["masks"]?.intValue == 1 && values["visible"]?.intValue == 1
                && values["ctorCalls"]?.intValue == 1 && values["glCalls"]?.intValue == 1
            record("mask", extra: data + " overlayOK=\(overlayOK)")
        } catch {
            record("maskUnavailable")
        }
    }

    func close() {
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        page.orderFixtureEvent = nil
        page.close()
    }
}
