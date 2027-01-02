import CoreLocation
import Foundation
import JavaScriptCore
import UIKit
import WebKit
import XCTest
@testable import DshIOS

final class MiniAppFilesTests: XCTestCase {
    func testMiniAppCompilerStillTransformsTypeScriptAndJSXAfterLaunch() throws {
        let code = try MiniAppCompiler.shared.compile(
            "const title: string = 'hello'; export default <div>{title}</div>;",
            file: "LaunchCompilerCheck.tsx"
        ).get()
        XCTAssertTrue(code.contains("react/jsx-runtime"))
        XCTAssertTrue(code.contains("hello"))
        XCTAssertFalse(code.contains(": string"))
        XCTAssertFalse(code.contains("<div>"))
    }

    @MainActor
    func testDeviceRequestsRejectUnknownValuesAndNumericBooleans() {
        typealias Request = MiniAppDeviceMessages.Request
        XCTAssertEqual(Request(["method": "screen.keepOn", "on": true]), .screen(true))
        XCTAssertEqual(Request(["method": "screen.keepOn", "on": false]), .screen(false))
        XCTAssertNil(Request(["method": "screen.keepOn", "on": 1]))
        XCTAssertNil(Request(["method": "screen.keepOn", "on": false, "scene": "other"]))
        XCTAssertEqual(Request(["method": "vibrate.short", "style": "heavy"]), .short("heavy"))
        XCTAssertNil(Request(["method": "vibrate.short", "style": "unknown"]))
        XCTAssertEqual(Request(["method": "vibrate.long"]), .long)
        XCTAssertEqual(Request(["method": "camera.scanCode"]), .scanCode)
        XCTAssertNil(Request(["method": "camera.scanCode", "image": "unexpected"]))
        XCTAssertEqual(Request(["method": "location.getCurrent", "accuracy": "approximate"]), .location(.approximate))
        XCTAssertNil(Request(["method": "location.getCurrent", "accuracy": true]))
        XCTAssertNil(Request(["method": "location.getCurrent", "accuracy": "precise", "watch": true]))
    }

    @MainActor
    func testCalendarBridgeRejectsUnboundedReadsAndUnexpectedWriteArguments() {
        typealias Request = MiniAppDeviceMessages.Request
        let date = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(Request(["method": "calendar.getEvents", "from": 100, "to": 200]),
                       .calendarRead(date, date.addingTimeInterval(100)))
        XCTAssertNil(Request(["method": "calendar.getEvents", "from": true, "to": 200]))
        XCTAssertNil(Request(["method": "calendar.getEvents", "from": 100, "to": Double.infinity]))
        XCTAssertNil(Request(["method": "calendar.getEvents", "from": 100, "to": 32 * 86_400]))
        XCTAssertNil(Request(["method": "calendar.addEvent", "title": "Event", "start": 100, "commit": true]))
        XCTAssertNil(Request(["method": "calendar.addEvent", "title": "Event", "start": 100, "allDay": 1]))
        XCTAssertNil(Request(["method": "calendar.addEvent", "title": "Event", "start": 100, "end": 99]))
        if case .calendarAdd(let draft)? = Request(["method": "calendar.addEvent", "title": "Event", "start": 100, "allDay": true]) {
            XCTAssertTrue(draft.allDay)
            XCTAssertEqual(draft.start, date)
        } else { XCTFail("A valid event draft was rejected") }
    }

    @MainActor
    func testPhotoSaveRejectsClaimedMediaThatIsNotDecodable() async throws {
        let malformed = try XCTUnwrap(MiniAppPhotoSave.Payload(["method": "photos.save", "data": "..", "type": "image/png"]))
        let forged = try XCTUnwrap(MiniAppPhotoSave.Payload(["method": "photos.save", "data": "AQID", "type": "video/mp4"]))
        let invalidBase64 = await MiniAppPhotoSave.Decoder.shared.prepare(malformed)
        let invalidMovie = await MiniAppPhotoSave.Decoder.shared.prepare(forged)
        XCTAssertNil(invalidBase64)
        XCTAssertNil(invalidMovie)
        XCTAssertNil(MiniAppDeviceMessages.Request(["method": "photos.save", "data": "", "type": "image/png"]))
        XCTAssertNil(MiniAppDeviceMessages.Request(["method": "photos.save", "url": "file:///outside.png", "type": "image/png"]))
    }

    @MainActor
    func testLocationDeliveryRequiresCurrentSystemAuthorization() {
        XCTAssertTrue(MiniAppLocation.canDeliver(.approximate, status: .authorizedWhenInUse, precision: .reducedAccuracy))
        XCTAssertTrue(MiniAppLocation.canDeliver(.precise, status: .authorizedAlways, precision: .fullAccuracy))
        XCTAssertFalse(MiniAppLocation.canDeliver(.precise, status: .authorizedWhenInUse, precision: .reducedAccuracy))
        for status in [CLAuthorizationStatus.denied, .restricted, .notDetermined] {
            XCTAssertFalse(MiniAppLocation.canDeliver(.approximate, status: status, precision: .fullAccuracy))
            XCTAssertFalse(MiniAppLocation.canDeliver(.precise, status: status, precision: .fullAccuracy))
        }
    }

    @MainActor
    func testApproximateLocationNeverReturnsRawCoordinatesOrAltitude() {
        let now = Date(timeIntervalSince1970: 60_000)
        let point = CLLocationCoordinate2D(latitude: 35.12345, longitude: -122.12345)
        let fix = CLLocation(coordinate: point, altitude: 80, horizontalAccuracy: 12, verticalAccuracy: 3, timestamp: now)
        let approximate = MiniAppLocation.payload(for: fix, accuracy: .approximate, now: now)
        XCTAssertEqual(approximate?["latitude"] as? Double, 35.12)
        XCTAssertEqual(approximate?["longitude"] as? Double, -122.12)
        XCTAssertEqual(approximate?["accuracy"] as? Double, 1000)
        XCTAssertTrue(approximate?["altitude"] is NSNull)
        let precise = MiniAppLocation.payload(for: fix, accuracy: .precise, now: now)
        XCTAssertEqual(precise?["latitude"] as? Double, 35.12345)
        XCTAssertEqual(precise?["altitude"] as? Double, 80)
        XCTAssertNil(MiniAppLocation.payload(for: fix, accuracy: .approximate, now: now.addingTimeInterval(61)))
    }

    @MainActor
    func testReleasingMiniAppScreenDoesNotReleaseAnActiveCall() {
        let call = UUID(), miniApp = UUID()
        let shared = UIApplication.shared
        let prior = shared.isIdleTimerDisabled
        defer {
            ScreenAwake.set(false, owner: call)
            ScreenAwake.set(false, owner: miniApp)
            shared.isIdleTimerDisabled = prior
        }
        shared.isIdleTimerDisabled = false
        for (first, second) in [(call, miniApp), (miniApp, call)] {
            ScreenAwake.set(true, owner: first)
            ScreenAwake.set(true, owner: second)
            ScreenAwake.set(false, owner: first)
            ScreenAwake.set(false, owner: first)
            XCTAssertTrue(shared.isIdleTimerDisabled)
            ScreenAwake.set(false, owner: second)
            XCTAssertFalse(shared.isIdleTimerDisabled)
        }
    }

    @MainActor
    func testNativeAgentRequestRejectsUntrustedRoutingFields() {
        typealias Request = MiniAppAgentMessages.Request
        XCTAssertEqual(Request(["method": "run", "prompt": "hello", "session": "own"])?.session, "own")
        XCTAssertNil(Request(["method": "start", "prompt": "hello", "session": NSNull()])?.session)
        XCTAssertNil(Request(["method": "run", "prompt": "hello", "session": 42]))
        XCTAssertNil(Request(["method": "run", "prompt": "hello", "workspaceId": "other"]))
        XCTAssertNil(Request(["method": "run", "prompt": "hello", "requestId": "other"]))
        XCTAssertEqual(Request(["method": "run", "prompt": "hello", "statusID": "1"])?.statusID, "1")
        XCTAssertNil(Request(["method": "run", "prompt": "hello", "statusID": "1'2"]))
        XCTAssertNil(Request(["method": "start", "prompt": "hello", "statusID": "1"]))
        XCTAssertNil(Request(["method": "run", "prompt": String(repeating: "😀", count: 6001)]))
        XCTAssertNil(Request(["method": "cancel", "prompt": "hello"]))
        XCTAssertNotNil(Request(["method": "sessions"]))
        XCTAssertNil(Request(["method": "sessions", "session": "other"]))
        XCTAssertNil(Request(["method": "open"]))
        XCTAssertNil(Request(["method": "open", "session": "own", "prompt": "hello"]))
        XCTAssertEqual(Request(["method": "open", "session": "own"])?.session, "own")
    }

    func testAgentReplyUsesOnlyTheAdmittedCompletedTurn() {
        let first = miniAppTurn(1, request: "other", answer: "private")
        let own = miniAppTurn(2, request: "mine", answer: "expected")
        var reply = MiniAppAgentReply(requestID: "mine")
        first.forEach { reply.observe($0) }
        reply.observe(["type": "agent/inbox/spliced", "data": ["inserted": [own[1]["data"]]]])
        XCTAssertEqual(reply.outcome, .waiting)
        own.dropFirst().forEach { reply.observe($0) }
        XCTAssertEqual(reply.outcome, .waiting, "Reconnect may start after the turn boundary")
        reply = MiniAppAgentReply(requestID: "mine")
        (first + own + miniAppTurn(3, request: "later", answer: "later")).forEach { reply.observe($0) }
        XCTAssertEqual(reply.outcome, .reply("expected"))
    }

    func testAgentHistoryRecoversAClippedTurnOnlyFromTheSameContiguousLogCut() throws {
        func events(_ values: [JSON], startingAt first: Int) -> [JSON] {
            values.enumerated().map { index, value in
                var fields = value.object
                fields["seq"] = .number(Double(first + index))
                return .object(fields)
            }
        }
        func page(_ values: [JSON], cursor: Int = 3, more: Bool) -> JSON {
            ["cursor": .number(Double(cursor)), "hasMore": .bool(more),
             "records": .array(values.map { ["type": "event", "event": $0] })]
        }
        let turn = miniAppTurn(1, request: "mine", answer: "expected")
        let sequence = events(turn, startingAt: 0)
        var history = try XCTUnwrap(MiniAppAgentHistory(page(Array(sequence.suffix(2)), more: true)))
        XCTAssertTrue(history.needsEarlierBoundary)
        XCTAssertFalse(history.prepend(page(Array(sequence.prefix(2)), cursor: 4, more: false)))
        XCTAssertFalse(history.prepend(page([sequence[0]], more: false)), "A gap could conceal extra input")
        XCTAssertFalse(history.prepend(page(Array(sequence.prefix(3)), more: false)), "Overlaps may replay input")
        XCTAssertTrue(history.prepend(page(Array(sequence.prefix(2)), more: false)))
        XCTAssertFalse(history.needsEarlierBoundary)
        var reply = MiniAppAgentReply(requestID: "mine")
        history.events.forEach { reply.observe($0) }
        XCTAssertEqual(reply.outcome, .reply("expected"))

        let mixed = events([turn[0], miniAppTurn(1, request: "other", answer: "private")[1], turn[1], turn[2], turn[3]], startingAt: 0)
        var mixedHistory = try XCTUnwrap(MiniAppAgentHistory(page(Array(mixed.suffix(3)), cursor: 4, more: true)))
        XCTAssertTrue(mixedHistory.prepend(page(Array(mixed.prefix(2)), cursor: 4, more: false)))
        reply = MiniAppAgentReply(requestID: "mine")
        mixedHistory.events.forEach { reply.observe($0) }
        XCTAssertEqual(reply.outcome, .unavailable)
        XCTAssertNil(MiniAppAgentHistory(page([sequence[1], sequence[3]], more: true)))
    }

    func testAgentReplyRefusesBatchedInputsFailureAndTextBeforeTools() {
        let first = miniAppTurn(1, request: "mine", answer: "expected")
        let laterStep: JSON = ["type": "step/start", "data": ["turn": 1, "step": 2]]
        let scenarios: [[JSON]] = [
            [first[0], first[1], first[1], first[2], first[3]],
            [first[0], first[1], first[2], laterStep, first[3]],
            [first[0], first[1], miniAppTurn(1, request: "other", answer: "private")[1], first[2], first[3]],
            [first[0], first[1], first[2], miniAppTurn(1, request: "other", answer: "private")[1], first[3]],
            [first[0], first[1], first[2], ["type": "turn/end", "data": ["turn": 1, "reason": ["kind": "aborted"]]]],
            [first[0], first[1], ["type": "assistant/message", "surfaceOp": "append", "data": ["turn": 1, "message": ["content": [["type": "text", "text": "before"], ["type": "tool-call"]]]]], first[3]],
            [first[0], first[1], ["type": "assistant/message", "surfaceOp": "append", "data": ["turn": 1, "message": ["content": [["type": "tool-call"], ["type": "text", "text": "still the tool step"]]]]], first[3]],
            [first[0], first[1], ["type": "assistant/message", "surfaceOp": "append", "data": ["turn": 1, "interrupted": true, "message": ["content": [["type": "text", "text": "partial"]]]]], first[3]],
            [first[0], first[1], first[2], ["type": "assistant/attempt", "data": ["turn": 1]], first[3]],
        ]
        for events in scenarios {
            var reply = MiniAppAgentReply(requestID: "mine")
            events.forEach { reply.observe($0) }
            XCTAssertEqual(reply.outcome, .unavailable)
        }
        var recovered = MiniAppAgentReply(requestID: "mine")
        let failedAttempt: JSON = ["type": "assistant/attempt", "data": ["turn": 1]]
        ([first[0], first[1], failedAttempt, laterStep, first[2], first[3]]).forEach { recovered.observe($0) }
        XCTAssertEqual(recovered.outcome, .reply("expected"))
    }

    private func miniAppTurn(_ turn: Int, request: String, answer: String) -> [JSON] {
        let turn = JSON.number(Double(turn))
        return [
            ["type": "turn/start", "data": ["turn": turn]],
            ["type": "user/message", "surfaceOp": "append", "data": ["source": ["kind": "user", "rpcId": .string(request)]]],
            ["type": "assistant/message", "surfaceOp": "append", "data": ["turn": turn, "message": ["content": [["type": "text", "text": .string(answer)]]]]],
            ["type": "turn/end", "data": ["turn": turn, "reason": ["kind": "completed"]]],
        ]
    }

    @MainActor
    func testNativeRegistryDoesNotTransferSessionsToRecreatedFolder() throws {
        try withFolder { fixture in
            let files = FileManager.default
            let folder = fixture.appending(path: "notes", directoryHint: .isDirectory)
            func install() throws -> MiniApp {
                try files.createDirectory(at: folder, withIntermediateDirectories: false)
                try Data("<html></html>".utf8).write(to: folder.appending(path: "index.html"))
                return try XCTUnwrap(MiniApp.load(folder))
            }
            let registryFile = fixture.appending(path: "native-registry.json")
            @MainActor
            func registry() -> MiniAppSessionRegistry {
                MiniAppSessionRegistry(file: registryFile) { $0 == "notes" && files.fileExists(atPath: folder.path) ? folder : nil }
            }
            let initial = try install()
            let initialID = try XCTUnwrap(registry().begin(initial))
            XCTAssertTrue(try registry().isCurrent(initial, installation: initialID))
            XCTAssertTrue(try registry().record("s", app: initial, workspaceID: "w", installation: initialID))
            XCTAssertTrue(try registry().permits("s", app: initial, workspaceID: "w", liveSessions: ["s"]))
            XCTAssertEqual(try registry().ownedSessions(app: initial, workspaceID: "w", liveSessions: ["s", "unowned"]), ["s"])
            XCTAssertTrue(try registry().ownedSessions(app: initial, workspaceID: "other", liveSessions: ["s"]).isEmpty)
            try files.moveItem(at: folder, to: fixture.appending(path: "old-notes"))
            let replacement = try install()
            XCTAssertFalse(try registry().isCurrent(replacement, installation: initialID))
            XCTAssertTrue(try registry().ownedSessions(app: replacement, workspaceID: "w", liveSessions: ["s"]).isEmpty)
            XCTAssertFalse(try registry().permits("s", app: replacement, workspaceID: "w", liveSessions: ["s"]))
            let newID = try XCTUnwrap(registry().begin(replacement))
            XCTAssertNotEqual(newID, initialID)
            XCTAssertTrue(try registry().isCurrent(replacement, installation: newID))
            XCTAssertFalse(try registry().isCurrent(replacement, installation: initialID))
            XCTAssertFalse(try registry().record("late", app: replacement, workspaceID: "w", installation: initialID))
            XCTAssertFalse(try registry().permits("s", app: replacement, workspaceID: "w", liveSessions: ["s"]))
        }
    }

    func testMiniAppSessionLedgerRejectsOtherAppsWorkspacesAndMissingSessions() throws {
        var ledger = MiniAppSessionLedger()
        let installation = UUID()
        XCTAssertTrue(ledger.recordCreatedSession("s1", appID: "notes", workspaceID: "original", installation: installation))
        XCTAssertFalse(ledger.recordCreatedSession("s1", appID: "other", workspaceID: "original", installation: UUID()))
        let saved = try JSONEncoder().encode(ledger)
        var reopened = try JSONDecoder().decode(MiniAppSessionLedger.self, from: saved)
        XCTAssertTrue(reopened.permits("s1", appID: "notes", workspaceID: "original", installation: installation, liveSessions: ["s1"]))
        XCTAssertFalse(reopened.permits("s1", appID: "other", workspaceID: "original", installation: installation, liveSessions: ["s1"]))
        XCTAssertFalse(reopened.permits("s1", appID: "notes", workspaceID: "replacement", installation: installation, liveSessions: ["s1"]))
        XCTAssertFalse(reopened.permits("s1", appID: "notes", workspaceID: "original", installation: UUID(), liveSessions: ["s1"]))
        XCTAssertFalse(reopened.permits("s1", appID: "notes", workspaceID: "original", installation: installation, liveSessions: []))
        XCTAssertFalse(reopened.permits("ordinary", appID: "notes", workspaceID: "original", installation: installation, liveSessions: ["ordinary"]))
        reopened.removeWorkspace("original")
        XCTAssertFalse(reopened.permits("s1", appID: "notes", workspaceID: "original", installation: installation, liveSessions: ["s1"]))
    }

    func testStorageChangesDeliverExternalUpdatesAndSuppressOwnWrites() throws {
        try withFolder { folder in
            let storage = MiniAppStorage(appFolder: folder)
            var observer = MiniAppStorageChanges()
            let poll = ["method": "changes"]
            try storage.write("deleted", json: "true")
            _ = try observer.reply(to: ["method": "watch"], storage: storage)
            _ = try observer.reply(to: ["method": "set", "key": "local", "json": "1"], storage: storage)
            XCTAssertEqual(try observer.reply(to: poll, storage: storage), "[]")
            try storage.write("a", json: #"{"city":"广州"}"#)
            try storage.write("b", json: "false")
            try storage.remove("deleted")
            XCTAssertEqual(try observer.reply(to: poll, storage: storage),
                           #"[{"key":"a","value":{"city":"广州"}},{"key":"b","value":false}]"#)
            XCTAssertEqual(try observer.reply(to: poll, storage: storage), #"[{"key":"deleted","value":null}]"#)
            XCTAssertEqual(try observer.reply(to: poll, storage: storage), "[]")
        }
    }

    func testStorageChangesDoNotStarveLaterKeysUnderRepeatedWrites() throws {
        try withFolder { folder in
            let storage = MiniAppStorage(appFolder: folder)
            var watcher = MiniAppStorageChanges()
            _ = try watcher.reply(to: ["method": "watch"], storage: storage)
            for key in ["a", "b", "z"] { try storage.write(key, json: "1") }
            let request = ["method": "changes"]
            XCTAssertEqual(try watcher.reply(to: request, storage: storage),
                           #"[{"key":"a","value":1},{"key":"b","value":1}]"#)
            for key in ["a", "b"] { try storage.write(key, json: "22") }
            XCTAssertEqual(try watcher.reply(to: request, storage: storage),
                           #"[{"key":"z","value":1},{"key":"a","value":22}]"#)
        }
    }

    @MainActor
    func testMediaGrantRequiresEachCapabilityAndExpiresOnRevocationOrRepublish() throws {
        try withFolder { folder in
            try Data("<html></html>".utf8).write(to: folder.appending(path: "index.html"))
            let manifest = folder.appending(path: "app.json")
            try Data(#"{"permissions":{"camera":"Show a preview","microphone":"Record a note","location":"Local weather","locationPrecise":"Set a pin","calendar":"Show appointments"}}"#.utf8).write(to: manifest)
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
            let grants = MiniAppMediaGrants(app: try XCTUnwrap(MiniApp.load(folder)))
            let camera = try XCTUnwrap(grants.declaration(.camera))
            let microphone = try XCTUnwrap(grants.declaration(.microphone))
            let location = try XCTUnwrap(grants.declaration(.location))
            let precise = try XCTUnwrap(grants.declaration(.locationPrecise))
            let calendar = try XCTUnwrap(grants.declaration(.calendar))
            XCTAssertTrue(grants.allow(.location, reviewed: location))
            XCTAssertFalse(grants.isAllowed(.locationPrecise))
            XCTAssertFalse(grants.allow(.locationPrecise, reviewed: location))
            XCTAssertTrue(grants.allow(.locationPrecise, reviewed: precise))
            XCTAssertFalse(grants.isAllowed(.calendar))
            XCTAssertFalse(grants.allow(.calendar, reviewed: precise))
            XCTAssertTrue(grants.allow(.calendar, reviewed: calendar))
            XCTAssertFalse(grants.allow(.microphone, reviewed: camera))
            XCTAssertTrue(grants.allow(.camera, reviewed: camera))
            XCTAssertTrue(grants.permits([.camera]))
            XCTAssertFalse(grants.permits([.camera, .microphone]))
            XCTAssertTrue(grants.allow(.microphone, reviewed: microphone))
            XCTAssertTrue(grants.permits([.camera, .microphone]))
            grants.revokeAll()
            XCTAssertFalse(grants.permits([.camera]))
            XCTAssertFalse(grants.isAllowed(.locationPrecise))
            XCTAssertFalse(grants.isAllowed(.calendar))
            try Data(#"{"permissions":{"camera":"A different purpose"}}"#.utf8).write(to: manifest)
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
            XCTAssertFalse(grants.allow(.camera, reviewed: camera))
            XCTAssertFalse(grants.allow(.microphone, reviewed: microphone))
            XCTAssertFalse(grants.allow(.locationPrecise, reviewed: precise))
            XCTAssertFalse(grants.allow(.calendar, reviewed: calendar))
            XCTAssertFalse(grants.permits([]))
        }
    }

    @MainActor
    func testPublishedWebViewStorageRejectsStaleAndDetachedPages() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let home = folder.appending(path: "index.html")
        func writeHome(_ title: String) throws {
            try Data("<!doctype html><html><head><title>\(title)</title></head><body></body></html>".utf8).write(to: home)
        }
        try writeHome("initial")
        try Data(#"{"name":"Fixture","icon":"🧪","permissions":{"agent":"Test declared access","screen":"Test screen permission","camera":"Test camera permission","calendar":"Test calendar permission"}}"#.utf8)
            .write(to: folder.appending(path: "app.json"))
        let app = try XCTUnwrap(MiniApp.load(folder))
        XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
        let url = try XCTUnwrap(URL(string: "fishapp://\(app.id)/"))

        func open(_ title: String) async throws -> (WKWebView, MiniAppPage, MiniAppWebView.Coordinator) {
            let page = MiniAppPage()
            let coordinator = MiniAppWebView.Coordinator(page: page, app: app) { _ in
                XCTFail("No Agent message should be routed by this fixture")
            }
            let config = MiniAppWebView.configuration(app: app, coordinator: coordinator, dataStore: .nonPersistent()) {
                $0 == app.id ? app.folder : nil
            }
            let view = WKWebView(frame: .zero, configuration: config)
            page.webView = view
            let didFinish = expectation(description: "Loaded \(title) Mini App")
            let observer = MiniAppTestNavigation(didFinish)
            view.navigationDelegate = observer
            view.load(URLRequest(url: url))
            // Starting the first WebKit process can take longer on a busy simulator.
            await fulfillment(of: [didFinish], timeout: 30)
            withExtendedLifetime(observer) {}
            // WKWebView.title is updated separately from the navigation callback.
            let documentTitle = try await view.callAsyncJavaScript("return document.title;", arguments: [:], contentWorld: .page)
            XCTAssertEqual(documentTitle as? String, title)
            return (view, page, coordinator)
        }

        func script(_ body: String, in view: WKWebView) async throws -> String? {
            try await view.callAsyncJavaScript(body, arguments: [:], contentWorld: .page) as? String
        }

        let (initial, initialPage, initialCoordinator) = try await open("initial")
        defer { MiniAppWebView.dismantleUIView(initial, coordinator: initialCoordinator) }
        let denied = try await script("try { await fishpocket.agent.start('hello'); return 'accepted'; } catch (e) { return String(e); }", in: initial)
        XCTAssertTrue(denied?.contains("Agent access not granted") == true)
        let device = try await script("return typeof fishpocket.screen + ':' + typeof fishpocket.vibrate;", in: initial)
        XCTAssertEqual(device, "object:undefined")
        let offscreen = try await script("try { await fishpocket.screen.keepOn(true); return 'accepted'; } catch (e) { return String(e); }", in: initial)
        XCTAssertTrue(offscreen?.contains("Screen access unavailable") == true)
        let camera = try await script("return typeof fishpocket.camera;", in: initial)
        XCTAssertEqual(camera, MiniAppCodeScanner.supported ? "object" : "undefined")
        let geoDenied = try await script("return await new Promise(resolve => navigator.geolocation.getCurrentPosition(() => resolve('accepted'), error => resolve(String(error.code))));", in: initial)
        XCTAssertEqual(geoDenied, "1", "An installed app without a location declaration cannot reach browser location")
        let scanDenied = try await script("try { await webkit.messageHandlers.fireflyAppDevice.postMessage({method: 'camera.scanCode'}); return 'accepted'; } catch (e) { return String(e); }", in: initial)
        XCTAssertTrue(scanDenied?.contains("Camera access unavailable") == true)
        let calendarDenied = try await script("try { await fishpocket.calendar.getEvents({from: 0, to: 1000}); return 'accepted'; } catch (e) { return String(e); }", in: initial)
        XCTAssertTrue(calendarDenied?.contains("Calendar access unavailable") == true)
        let wrote = try await script("await fishpocket.storage.set('item', {title: '小岛'}); return (await fishpocket.storage.get('item')).title;", in: initial)
        XCTAssertEqual(wrote, "小岛")

        // Publish changed content without reloading the initial WebView.
        try writeHome("next version")
        XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
        let probe = "try { await fishpocket.storage.set('item', 'unexpected'); return 'accepted'; } catch { return 'refused'; }"
        let stale = try await script(probe, in: initial)
        XCTAssertEqual(stale, "refused")
        XCTAssertTrue(initialPage.webView === initial)

        let (current, currentPage, currentCoordinator) = try await open("next version")
        defer { MiniAppWebView.dismantleUIView(current, coordinator: currentCoordinator) }
        let persisted = try await script("return (await fishpocket.storage.get('item')).title;", in: current)
        XCTAssertEqual(persisted, "小岛")
        currentPage.webView = nil
        let detached = try await script(probe, in: current)
        XCTAssertEqual(detached, "refused")
        XCTAssertEqual(try MiniAppStorage(appFolder: folder).read("item"), #"{"title":"小岛"}"#)
    }

    func testSDKStorageBoundsAndIsolation() throws {
        try withFolder { first in
            try withFolder { second in
                let a = MiniAppStorage(appFolder: first)
                let b = MiniAppStorage(appFolder: second)
                try a.write("entry", json: #"{"label":"照片"}"#)
                try b.write("entry", json: "true")
                XCTAssertEqual(try MiniAppStorage(appFolder: first).read("entry"), #"{"label":"照片"}"#)
                XCTAssertEqual(try b.read("entry"), "true")
                XCTAssertThrowsError(try a.write("../escape", json: "0"))
                XCTAssertThrowsError(try a.write("entry", json: "{invalid"))
                XCTAssertThrowsError(try a.write("entry", json: String(repeating: "1", count: MiniAppStorage.maxBytes + 1)))
                let real = first.appendingPathComponent(".sdk-storage/entry.json")
                let preview = MiniAppServer()
                for path in [".sdk-storage", "%2Esdk-storage", ".SDK-STORAGE"] {
                    let url = try XCTUnwrap(URL(string: "fishapp://fixture/\(path)/entry.json"))
                    XCTAssertEqual(preview.respond(to: url, sourceFolder: { _ in first }).status, 404)
                }
                let link = second.appendingPathComponent(".sdk-storage/link.json")
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
                XCTAssertThrowsError(try b.read("link"))
                XCTAssertThrowsError(try b.write("link", json: "1"))
                XCTAssertThrowsError(try b.remove("link"))
                XCTAssertEqual(try b.keys(), ["entry"])
                try b.remove("entry")
                XCTAssertNil(try b.read("entry"))
                XCTAssertNotNil(try a.read("entry"))
            }
        }
    }

    func testAgentDraftLimitsAndWhitespace() {
        XCTAssertEqual(MiniAppServer.agentDraft("  检查这份记录\n"), "检查这份记录")
        XCTAssertNil(MiniAppServer.agentDraft("\n\t "))
        XCTAssertNotNil(MiniAppServer.agentDraft(String(repeating: "😀", count: 250)))
        XCTAssertNil(MiniAppServer.agentDraft(String(repeating: "😀", count: 251)))
    }

    func testPermissionsReadOnlyTheRequestedDeclaration() {
        let data = Data(#"{"permissions":{"agentDraft":"Review first","location":{"en":"Nearby"},"camera":true}}"#.utf8)
        XCTAssertTrue(MiniAppServer.permitsAgentDraft(manifest: data))
        XCTAssertNil(MiniAppServer.permissionReason("camera", in: data))
        XCTAssertNil(MiniAppServer.permissionReason("location", in: data), "Localized device permissions are not implemented yet")
        XCTAssertNil(MiniAppServer.permissionReason("microphone", in: data))
    }

    func testAgentDraftRequiresPermissionInPublishedManifest() throws {
        try withFolder { folder in
            let declaration = Data(#"{"permissions":{"agentDraft":"Prepare a draft for review"}}"#.utf8)
            try declaration.write(to: folder.appending(path: "app.json"))
            XCTAssertFalse(MiniAppServer.permitsAgentDraft(in: folder))
            let published = folder.appending(path: MiniAppPublisher.buildFolder)
            try FileManager.default.createDirectory(at: published, withIntermediateDirectories: false)
            try Data("<html></html>".utf8).write(to: published.appending(path: "index.html"))
            try Data("{}".utf8).write(to: published.appending(path: "build.json"))
            let manifest = published.appending(path: "app.json")
            try Data(#"{"permissions":{"agentDraft":true}}"#.utf8).write(to: manifest)
            XCTAssertFalse(MiniAppServer.permitsAgentDraft(in: folder))
            try declaration.write(to: manifest)
            XCTAssertTrue(MiniAppServer.permitsAgentDraft(in: folder))
            try Data("{}".utf8).write(to: manifest)
            XCTAssertFalse(MiniAppServer.permitsAgentDraft(in: folder))
        }
    }

    func testAgentDraftPermissionIsBoundToPublication() throws {
        try withFolder { folder in
            let files = FileManager.default
            let build = folder.appending(path: MiniAppPublisher.buildFolder)
            let previous = folder.appending(path: MiniAppPublisher.previousFolder)
            let permission = #"{"permissions":{"agentDraft":"Prepare a draft for review"}}"#
            func writeSnapshot(_ id: String, _ manifest: String) throws {
                try files.createDirectory(at: build, withIntermediateDirectories: false)
                try Data("<html></html>".utf8).write(to: build.appending(path: "index.html"))
                try Data(#"{"publicationID":"\#(id)"}"#.utf8).write(to: build.appending(path: "build.json"))
                try Data(manifest.utf8).write(to: build.appending(path: "app.json"))
            }
            try writeSnapshot("first", permission)
            let first = try XCTUnwrap(MiniAppServer.agentDraftPublication(in: folder))
            try files.moveItem(at: build, to: previous)
            XCTAssertEqual(MiniAppServer.agentDraftPublication(in: folder), first)
            try writeSnapshot("second", permission)
            let second = try XCTUnwrap(MiniAppServer.agentDraftPublication(in: folder))
            XCTAssertNotEqual(first, second)
            try Data("{}".utf8).write(to: build.appending(path: "app.json"))
            XCTAssertNil(MiniAppServer.agentDraftPublication(in: folder), "Do not fall back after a permission is revoked")
        }
    }

    func testPendingPermissionCannotOutliveItsPublishedDeclaration() throws {
        try withFolder { folder in
            let current = folder.appending(path: MiniAppPublisher.buildFolder, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: current, withIntermediateDirectories: false)
            try Data("<html></html>".utf8).write(to: current.appending(path: "index.html"))
            try Data(#"{"publicationID":"fixture"}"#.utf8).write(to: current.appending(path: "build.json"))
            let manifest = current.appending(path: "app.json")
            try Data(#"{"permissions":{"agentDraft":"Prepare a draft","location":"Find nearby events"}}"#.utf8).write(to: manifest)
            let draft = try XCTUnwrap(MiniAppServer.permissionDeclaration("agentDraft", in: folder))
            let location = try XCTUnwrap(MiniAppServer.permissionDeclaration("location", in: folder))
            XCTAssertNotEqual(draft, location)
            XCTAssertEqual(location.reason, "Find nearby events")
            XCTAssertTrue(location.isCurrent())

            // This can occur while a native confirmation is on screen.
            try Data(#"{"permissions":{"agentDraft":"Prepare a draft"}}"#.utf8).write(to: manifest, options: .atomic)
            XCTAssertFalse(location.isCurrent())
            XCTAssertFalse(draft.isCurrent(), "A manifest changed since the draft was offered")
            XCTAssertNotNil(MiniAppServer.permissionDeclaration("agentDraft", in: folder))
            XCTAssertNil(MiniAppServer.permissionDeclaration("location", in: folder))
        }
    }

    func testPageMessageRequiresTheOpenedMiniAppsMainFrame() {
        let checks: [(Bool, String, String, Bool)] = [
            (true, "fishapp", "fixture", true),
            (false, "fishapp", "fixture", false),
            (true, "https", "fixture", false),
            (true, "fishapp", "different-app", false),
            (true, "data", "", false),
        ]
        for (mainFrame, scheme, host, allowed) in checks {
            XCTAssertEqual(MiniAppServer.acceptsPageMessage(appId: "fixture", isMainFrame: mainFrame,
                                                            scheme: scheme, host: host), allowed)
        }
    }

    func testJSONModulePreservesLiteralKeysAndRejectsInvalidJSON() throws {
        try withFolder { folder in
            try Data("<html></html>".utf8).write(to: folder.appending(path: "index.html"))
            let app = try XCTUnwrap(MiniApp.load(folder))
            let server = MiniAppServer()
            let url = try XCTUnwrap(URL(string: "fishapp://\(app.id)/data.json?module"))
            let context = try XCTUnwrap(JSContext())
            func load(_ json: String) throws -> JSValue? {
                try Data(json.utf8).write(to: folder.appending(path: "data.json"))
                let response = server.respond(to: url, sourceFolder: { _ in folder })
                XCTAssertEqual(response.status, 200)
                let module = String(decoding: response.body, as: UTF8.self)
                let prefix = "export default "
                XCTAssertTrue(module.hasPrefix(prefix) && module.hasSuffix(";"))
                let expression = module.dropFirst(prefix.count).dropLast()
                context.exception = nil
                return context.evaluateScript("(\(expression))")
            }
            let value = try XCTUnwrap(load(#"{"__proto__":{"label":"literal key"},"note":"行\n次"}"#))
            XCTAssertNil(context.exception)
            context.setObject(value, forKeyedSubscript: "fixture" as NSString)
            XCTAssertTrue(context.evaluateScript("Object.keys(fixture).includes('__proto__')")?.toBool() == true)
            XCTAssertEqual(value.forProperty("note")?.toString(), "行\n次")
            _ = try load("[1,]")
            XCTAssertNotNil(context.exception)
        }
    }

    private func withFolder(_ test: (URL) throws -> Void) throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: "mini-app-\(UUID().uuidString.lowercased())", directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        try test(folder)
    }

    func testAppUsesRegularHTMLOrComponentAndReadsCatalogMetadata() throws {
        try withFolder { folder in
            let component = folder.appending(path: "App.jsx")
            try Data("export default function App() {}".utf8).write(to: component)
            let icon = folder.appending(path: "icon.png")
            try Data([0]).write(to: icon)
            try Data(#"{"name":"Mini App fixture"}"#.utf8).write(to: folder.appending(path: "app.json"))
            let app = try XCTUnwrap(MiniApp.load(folder))
            XCTAssertEqual(app.name, "Mini App fixture")
            XCTAssertEqual(app.iconImage?.path, icon.path)
            XCTAssertEqual(MiniApp.entry(in: folder)?.path, component.path)

            let html = folder.appending(path: "index.html")
            try Data("<html></html>".utf8).write(to: html)
            XCTAssertEqual(MiniApp.entry(in: folder)?.path, html.path)
        }
    }

    func testPublishedCopyRequiresActualDirectoryAndRegularManifest() throws {
        try withFolder { folder in
            let files = FileManager.default
            let build = folder.appending(path: MiniAppPublisher.buildFolder, directoryHint: .isDirectory)
            try files.createDirectory(at: build, withIntermediateDirectories: false)
            try Data("<html></html>".utf8).write(to: build.appending(path: "index.html"))
            XCTAssertNil(MiniAppPublisher.served(folder))

            let manifest = build.appending(path: "build.json")
            try files.createDirectory(at: manifest, withIntermediateDirectories: false)
            XCTAssertNil(MiniAppPublisher.served(folder))
            try files.removeItem(at: manifest)

            try Data("{}".utf8).write(to: manifest)
            XCTAssertEqual(MiniAppPublisher.served(folder)?.path, build.path)
        }
    }

    func testFilePolicyChecksDirectoryComponentsAndPreservesUnicodePaths() throws {
        try withFolder { folder in
            let files = FileManager.default
            let pages = folder.appending(path: "页面", directoryHint: .isDirectory)
            try files.createDirectory(at: pages, withIntermediateDirectories: false)
            let page = pages.appending(path: "index.html")
            try Data("<html></html>".utf8).write(to: page)
            let filename = "\u{0301}note.txt"
            let file = pages.appendingPathComponent(filename)
            try Data("note".utf8).write(to: file)

            XCTAssertEqual(MiniAppFiles.directory("页面", in: folder)?.path, pages.path)
            XCTAssertEqual(MiniAppFiles.regularFile("页面/index.html", in: folder)?.path, page.path)
            XCTAssertEqual(MiniAppFiles.regularFile("页面/\(filename)", in: folder)?.path, file.path)
            XCTAssertNil(MiniAppFiles.regularFile("页面", in: folder))
            XCTAssertNil(MiniAppFiles.item("页面/index.html/missing", in: folder))

            // Local aliases are intentionally not part of the published file format either.
            let alias = folder.appending(path: "local-alias")
            try files.createSymbolicLink(at: alias, withDestinationURL: pages)
            XCTAssertNil(MiniAppFiles.directory("local-alias", in: folder))
            XCTAssertNil(MiniAppFiles.regularFile("local-alias/index.html", in: folder))
        }
    }

    func testUserResponsesUsePublishedPagesAndStayWithTheOpenedApp() throws {
        try withFolder { folder in
            let files = FileManager.default
            try Data("<html>draft</html>".utf8).write(to: folder.appending(path: "index.html"))
            let app = try XCTUnwrap(MiniApp.load(folder))
            let server = MiniAppServer(app: app)
            let build = folder.appending(path: MiniAppPublisher.buildFolder, directoryHint: .isDirectory)
            let pages = build.appending(path: "pages", directoryHint: .isDirectory)
            try files.createDirectory(at: pages, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: build.appending(path: "build.json"))
            try Data("<html>published home</html>".utf8).write(to: build.appending(path: "index.html"))
            try Data("<html>published section</html>".utf8).write(to: pages.appending(path: "index.html"))
            let marker = Data([1, 2, 3])
            try marker.write(to: pages.appending(path: "marker.png"))

            func request(_ host: String, _ path: String) throws -> MiniAppServer.Response {
                let url = try XCTUnwrap(URL(string: "fishapp://\(host)\(path)"))
                return server.respond(to: url, sourceFolder: { _ in folder })
            }
            for (path, expected) in [("/", "published home"), ("/pages/", "published section")] {
                let response = try request(app.id, path)
                XCTAssertEqual(response.status, 200)
                let html = String(decoding: response.body, as: UTF8.self)
                XCTAssertTrue(html.contains(expected))
                XCTAssertTrue(html.contains("importmap"))
                XCTAssertFalse(html.contains("draft"))
            }
            let resource = try request(app.id, "/pages/marker.png")
            XCTAssertEqual(resource.status, 200)
            XCTAssertEqual(resource.body, marker)
            XCTAssertEqual(try request("different-app", "/").status, 404)
            let homeURL = try XCTUnwrap(URL(string: "fishapp://\(app.id)/"))
            try withFolder { differentFolder in
                let otherBuild = differentFolder.appending(path: MiniAppPublisher.buildFolder, directoryHint: .isDirectory)
                try files.createDirectory(at: otherBuild, withIntermediateDirectories: false)
                try Data("{}".utf8).write(to: otherBuild.appending(path: "build.json"))
                try Data("<html>different app</html>".utf8).write(to: otherBuild.appending(path: "index.html"))
                XCTAssertEqual(server.respond(to: homeURL, sourceFolder: { _ in differentFolder }).status, 404)
            }

            // A directory cannot serve as a page (including the implicit index route).
            let index = pages.appending(path: "index.html")
            try files.removeItem(at: index)
            try files.createDirectory(at: index, withIntermediateDirectories: false)
            XCTAssertEqual(try request(app.id, "/pages/").status, 404)
        }
    }

    func testInterruptedReplacementKeepsServingTheLastPublishedMiniApp() throws {
        try withFolder { folder in
            let files = FileManager.default
            let home = folder.appending(path: "index.html")
            try Data("<html>unfinished draft</html>".utf8).write(to: home)
            let app = try XCTUnwrap(MiniApp.load(folder))
            let server = MiniAppServer(app: app)
            let current = folder.appending(path: MiniAppPublisher.buildFolder, directoryHint: .isDirectory)
            let previous = folder.appending(path: MiniAppPublisher.previousFolder, directoryHint: .isDirectory)
            try files.createDirectory(at: current, withIntermediateDirectories: false)
            try Data("{}".utf8).write(to: current.appending(path: "build.json"))
            try Data("<html>last published snapshot</html>".utf8).write(to: current.appending(path: "index.html"))

            // The first rename of the replacement completed; the new snapshot never arrived.
            try files.moveItem(at: current, to: previous)
            let url = try XCTUnwrap(URL(string: "fishapp://\(app.id)/"))
            func response() -> String {
                String(decoding: server.respond(to: url, sourceFolder: { _ in folder }).body, as: UTF8.self)
            }
            XCTAssertTrue(response().contains("last published snapshot"))
            XCTAssertFalse(response().contains("unfinished draft"))

            try files.createDirectory(at: current, withIntermediateDirectories: false)
            try Data("<html>next published snapshot</html>".utf8).write(to: current.appending(path: "index.html"))
            XCTAssertTrue(response().contains("last published snapshot"), "a folder without a manifest is not published")
            try Data("{}".utf8).write(to: current.appending(path: "build.json"))
            XCTAssertTrue(response().contains("next published snapshot"))
        }
    }

    func testUnpublishedWorkingFilesAreOnlyAvailableInPreview() throws {
        try withFolder { folder in
            try Data("<html>unpublished draft</html>".utf8).write(to: folder.appending(path: "index.html"))
            let app = try XCTUnwrap(MiniApp.load(folder))
            let url = try XCTUnwrap(URL(string: "fishapp://\(app.id)/"))
            let user = MiniAppServer(app: app).respond(to: url, sourceFolder: { _ in folder })
            XCTAssertEqual(user.status, 404)
            XCTAssertFalse(String(decoding: user.body, as: UTF8.self).contains("unpublished draft"))
            let preview = MiniAppServer().respond(to: url, sourceFolder: { _ in folder })
            XCTAssertEqual(preview.status, 200)
            XCTAssertTrue(String(decoding: preview.body, as: UTF8.self).contains("unpublished draft"))
        }
    }

    func testExampleRefreshProtectsEditsAndStorageAndCanResume() throws {
        try withFolder { root in
            let files = FileManager.default
            let installed = root.appending(path: "days", directoryHint: .isDirectory)
            let bundle = root.appending(path: "bundle", directoryHint: .isDirectory)
            try files.createDirectory(at: installed, withIntermediateDirectories: false)
            try files.createDirectory(at: bundle, withIntermediateDirectories: false)
            let originals = ["App.jsx", "style.css"]
            let old = Data("abc".utf8)
            let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            let fingerprints = Dictionary(uniqueKeysWithValues: originals.map { ($0, (bytes: old.count, digest: digest)) })
            func refresh() throws {
                try MiniAppExamples.refreshUneditedFiles(in: installed, from: bundle, originals: fingerprints)
            }
            let script = installed.appending(path: "App.jsx")
            let style = installed.appending(path: "style.css")
            let custom = installed.appending(path: "extra.js")
            let storage = MiniAppStorage(appFolder: installed)
            try storage.write("note", json: #"{"value":"keep"}"#)
            for name in originals {
                try old.write(to: installed.appending(path: name))
                try Data(name.utf8).write(to: bundle.appending(path: name))
            }
            // An edit with the same byte count, or a new source file, stops the whole update.
            try Data("xyz".utf8).write(to: style)
            try refresh()
            XCTAssertEqual(try Data(contentsOf: script), old)
            XCTAssertEqual(try Data(contentsOf: style), Data("xyz".utf8))
            try old.write(to: style)
            try old.write(to: custom)
            try refresh()
            XCTAssertEqual(try Data(contentsOf: style), old)
            XCTAssertEqual(try Data(contentsOf: script), old)
            try files.removeItem(at: custom)
            // An interrupted update already copied the first file.
            try Data("App.jsx".utf8).write(to: script)
            try refresh()
            try refresh()
            XCTAssertEqual(try Data(contentsOf: script), Data("App.jsx".utf8))
            XCTAssertEqual(try Data(contentsOf: style), Data("style.css".utf8))
            XCTAssertEqual(try storage.read("note"), #"{"value":"keep"}"#)
        }
    }

    @MainActor
    func testBundledMiniAppsRenderOnFirstOpenAndDiarySurvivesRepublishing() async throws {
        let files = FileManager.default
        let bundle = try XCTUnwrap(Bundle.main.url(forResource: "MiniAppExamples", withExtension: nil))
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let publisher = MiniAppPublisher { MiniAppFiles.directory($0, in: root) }
        for id in ["diary", "days", "fruit-flip", "habits", "pomodoro"] {
            let folder = root.appending(path: id, directoryHint: .isDirectory)
            try files.copyItem(at: bundle.appending(path: id, directoryHint: .isDirectory), to: folder)
            let app = try XCTUnwrap(MiniAppFiles.directory(id, in: root).flatMap(MiniApp.load))
            XCTAssertNil(MiniAppPublisher.served(folder))
            let result = await publisher.publish(app)
            XCTAssertEqual(result, .ready, id)
            let release = try XCTUnwrap(MiniAppPublisher.served(folder))
            let entry = try XCTUnwrap(MiniAppFiles.regularFile("App.jsx", in: release))
            let module = try String(contentsOf: entry, encoding: .utf8)
            XCTAssertTrue(module.contains("react/jsx-runtime"), id)
            XCTAssertTrue(module.contains("style.css?module"), id)

            let page = MiniAppPage()
            let coordinator = MiniAppWebView.Coordinator(page: page, app: app) { _ in
                XCTFail("An example should not request a draft")
            }
            let config = MiniAppWebView.configuration(app: app, coordinator: coordinator, dataStore: .nonPersistent()) {
                MiniAppFiles.directory($0, in: root)
            }
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
            page.webView = view
            defer { MiniAppWebView.dismantleUIView(view, coordinator: coordinator) }
            let url = try XCTUnwrap(URL(string: "fishapp://\(id)/"))

            func open(check: String) async throws {
                let loaded = expectation(description: "Published \(id) page loaded")
                let observer = MiniAppTestNavigation(loaded)
                view.navigationDelegate = observer
                view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
                await fulfillment(of: [loaded], timeout: 30)
                withExtendedLifetime(observer) {}
                // The document can finish before React's first commit and effects.
                for _ in 0..<100 {
                    let rendered = try await view.callAsyncJavaScript(check, arguments: [:], contentWorld: .page)
                    if rendered as? Bool == true { return }
                    try await Task.sleep(for: .milliseconds(100))
                }
                XCTFail("No interactive \(id) page. Errors: \(page.errors)")
            }

            try await open(check: """
                return !!document.querySelector('#root main button') && document.querySelectorAll('style').length > 1
                    && (location.hostname !== 'diary' || localStorage.getItem('diary.v1') !== null);
                """)
            if id == "days" {
                _ = try await view.callAsyncJavaScript("""
                    localStorage.setItem('days.v1', JSON.stringify([{id:'future', title:'Long count', date:'9999-01-01'}]));
                    localStorage.setItem('days.front', 'future');
                    """, arguments: [:], contentWorld: .page)
                try await open(check: """
                    const row = document.querySelector('.hero-count .count-number');
                    if (!row || row.style.getPropertyValue('--digits').trim() !== '7') return false;
                    // A headless web view may suspend the count-up animation. Measure
                    // its final value at the actual card width, independent of timing.
                    const probe = row.cloneNode(true);
                    probe.querySelector('b').textContent = '8888888';
                    row.after(probe);
                    const fits = probe.clientWidth > 0 && probe.scrollWidth <= probe.clientWidth + 1;
                    probe.remove();
                    return fits;
                    """)
            }
            if id == "diary" {
                _ = try await view.callAsyncJavaScript("""
                    localStorage.setItem('diary.v1', JSON.stringify({entries:{'2025-01-02':{text:'kept-on-rebuild'}}}));
                    """, arguments: [:], contentWorld: .page)
                // The manifest still has a matching fingerprint but the entry is gone.
                try files.removeItem(at: entry)
                XCTAssertNil(MiniAppPublisher.served(folder))
                let repaired = await publisher.publish(app, agentBusy: true)
                XCTAssertEqual(repaired, .ready)
                try await open(check: "return document.querySelector('.entry-text')?.textContent === 'kept-on-rebuild';")
            }
        }
    }

    func testManifestOnlyPublicationRebuildsWithoutCopyingPrivateFiles() throws {
        try withFolder { folder in
            let files = FileManager.default
            let home = folder.appending(path: "index.html")
            try Data("<html>first page</html>".utf8).write(to: home)
            let store = MiniAppStorage(appFolder: folder)
            try store.write("note", json: #"{"value":"kept"}"#)
            let current = folder.appending(path: MiniAppPublisher.buildFolder, directoryHint: .isDirectory)
            try files.createDirectory(at: current, withIntermediateDirectories: false)
            let manifest = current.appending(path: "build.json")
            try Data(#"{"fingerprint":"empty-list"}"#.utf8).write(to: manifest)
            XCTAssertNil(MiniAppPublisher.served(folder))
            XCTAssertNil(MiniAppServer.publication(in: folder))
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
            let published = try XCTUnwrap(MiniAppPublisher.served(folder))
            let before = try Data(contentsOf: manifest)
            XCTAssertEqual(try Data(contentsOf: published.appending(path: "index.html")), try Data(contentsOf: home))
            XCTAssertEqual(try files.contentsOfDirectory(atPath: published.path).sorted(), ["build.json", "index.html"])
            XCTAssertEqual(try store.read("note"), #"{"value":"kept"}"#)
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
            XCTAssertEqual(try Data(contentsOf: manifest), before, "No republish for unchanged sources")
        }
    }

    func testPublicationUsesRelativeNamesBelowAliasedContainer() throws {
        try withFolder { parent in
            let files = FileManager.default
            let physical = parent.appending(path: "physical", directoryHint: .isDirectory)
            let alias = parent.appendingPathComponent("container")
            let source = physical.appending(path: "sample", directoryHint: .isDirectory)
            let nested = source.appending(path: "资料", directoryHint: .isDirectory)
            try files.createDirectory(at: nested, withIntermediateDirectories: true)
            try files.createSymbolicLink(at: alias, withDestinationURL: physical)
            try Data("<html>home</html>".utf8).write(to: source.appending(path: "index.html"))
            let name = "\u{0301}百分比 100%.txt"
            try Data("asset".utf8).write(to: nested.appendingPathComponent(name))
            try files.createSymbolicLink(at: source.appendingPathComponent("linked"), withDestinationURL: nested)
            let app = alias.appending(path: "sample", directoryHint: .isDirectory)
            XCTAssertEqual(MiniAppPublisher.build(app), .ready)
            let built = try XCTUnwrap(MiniAppPublisher.served(source))
            let asset = try XCTUnwrap(MiniAppFiles.regularFile("资料/" + name, in: built))
            XCTAssertEqual(try String(contentsOf: asset, encoding: .utf8), "asset")
            XCTAssertFalse(files.fileExists(atPath: built.appending(path: "linked").path))
        }
    }

    func testConcurrentFirstOpenAndBusyRefreshKeepAStablePublication() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let home = folder.appending(path: "index.html")
        try Data("<html>first</html>".utf8).write(to: home)
        let app = try XCTUnwrap(MiniApp.load(folder))
        let publisher = MiniAppPublisher { $0 == app.id ? folder : nil }
        async let catalog = publisher.publish(app)
        async let opening = publisher.publish(app)
        let results = await [catalog, opening]
        XCTAssertEqual(results, [.ready, .ready])
        XCTAssertNil(MiniAppFiles.directory(MiniAppPublisher.previousFolder, in: folder))
        let page = try XCTUnwrap(MiniAppPublisher.served(folder)).appending(path: "index.html")
        try Data("<html>updated by agent</html>".utf8).write(to: home)
        let busy = await publisher.publish(app, agentBusy: true)
        XCTAssertEqual(busy, .ready)
        XCTAssertEqual(try String(contentsOf: page, encoding: .utf8), "<html>first</html>")
        let finished = await publisher.publish(app)
        XCTAssertEqual(finished, .ready)
        XCTAssertEqual(try Data(contentsOf: page), try Data(contentsOf: home))
        let last = try XCTUnwrap(MiniAppFiles.directory(MiniAppPublisher.previousFolder, in: folder))
        XCTAssertEqual(try String(contentsOf: last.appending(path: "index.html"), encoding: .utf8), "<html>first</html>")
    }

    func testEmptyAndUncompilableSourcesNeverPublishAndCanRetry() throws {
        try withFolder { folder in
            let files = FileManager.default
            let source = folder.appending(path: "App.jsx")
            XCTAssertEqual(MiniAppPublisher.build(folder), .sourceUnavailable)
            XCTAssertFalse(files.fileExists(atPath: folder.appending(path: MiniAppPublisher.buildFolder).path))
            try Data("export default function Broken( {".utf8).write(to: source)
            XCTAssertEqual(MiniAppPublisher.build(folder), .compilationFailed("App.jsx"))
            XCTAssertNil(MiniAppPublisher.served(folder))
            try Data("export default () => <p>ready</p>".utf8).write(to: source)
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
            XCTAssertNotNil(MiniAppPublisher.served(folder))
        }
    }

    func testManifestOnlyCurrentCannotDisplacePreviousDuringRepair() throws {
        try withFolder { folder in
            let files = FileManager.default
            let home = folder.appending(path: "index.html")
            let current = folder.appending(path: MiniAppPublisher.buildFolder, directoryHint: .isDirectory)
            let previous = folder.appending(path: MiniAppPublisher.previousFolder, directoryHint: .isDirectory)
            try Data("<html>last good</html>".utf8).write(to: home)
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
            try files.moveItem(at: current, to: previous)
            try files.createDirectory(at: current, withIntermediateDirectories: false)
            try Data("{}".utf8).write(to: current.appending(path: "build.json"))
            XCTAssertEqual(MiniAppPublisher.served(folder)?.path, previous.path)
            let bad = folder.appending(path: "broken.jsx")
            try Data("export default function Broken( {".utf8).write(to: bad)
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
            XCTAssertEqual(MiniAppPublisher.served(folder)?.path, previous.path)
            try files.removeItem(at: bad)
            try Data("<html>updated page</html>".utf8).write(to: home)
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
            XCTAssertEqual(MiniAppPublisher.served(folder)?.path, current.path)
            XCTAssertEqual(try String(contentsOf: previous.appending(path: "index.html"), encoding: .utf8), "<html>last good</html>")
            XCTAssertEqual(try Data(contentsOf: current.appending(path: "index.html")), try Data(contentsOf: home))
        }
    }

    func testInvalidUpdateKeepsTheLastPublishedMiniApp() throws {
        try withFolder { folder in
            let entry = folder.appending(path: "index.html")
            try Data("<html>stable release</html>".utf8).write(to: entry)
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready)
            let stable = try XCTUnwrap(MiniAppPublisher.served(folder))
            try Data("<html>broken draft</html>".utf8).write(to: entry)
            let source = folder.appending(path: "broken.jsx")
            try Data("export default function Broken( {".utf8).write(to: source)
            XCTAssertEqual(MiniAppPublisher.build(folder), .ready, "the last valid release remains available")
            XCTAssertEqual(MiniAppPublisher.served(folder)?.path, stable.path)
            XCTAssertEqual(try String(contentsOf: stable.appending(path: "index.html"), encoding: .utf8), "<html>stable release</html>")
            XCTAssertNil(MiniAppFiles.regularFile("broken.jsx", in: stable))
        }
    }
}

private final class MiniAppTestNavigation: NSObject, WKNavigationDelegate {
    let finished: XCTestExpectation
    private var settled = false

    init(_ finished: XCTestExpectation) { self.finished = finished }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        complete()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail("Mini App navigation did not start: \(error)")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail("Mini App navigation failed: \(error)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail("Mini App web content process terminated during navigation")
    }

    private func fail(_ message: String) {
        XCTFail(message)
        complete()
    }

    private func complete() {
        guard !settled else { return }
        settled = true
        finished.fulfill()
    }
}
