import AudioToolbox
import CoreFoundation
import EventKit
import Foundation
import Photos
import UIKit
import WebKit

@MainActor
final class MiniAppDeviceMessages: NSObject, WKScriptMessageHandlerWithReply {
    enum Request: Equatable {
        case short(String), long, screen(Bool), scanCode, location(MiniAppLocation.Accuracy)
        case calendarRead(Date, Date), calendarAdd(MiniAppCalendar.Draft)
        case savePhoto(MiniAppPhotoSave.Payload)

        init?(_ body: Any) {
            guard let fields = body as? [String: Any], let method = fields["method"] as? String else { return nil }
            switch method {
            case "vibrate.short":
                guard fields.count == 2, let style = fields["style"] as? String,
                      ["light", "medium", "heavy"].contains(style) else { return nil }
                self = .short(style)
            case "vibrate.long":
                guard fields.count == 1 else { return nil }
                self = .long
            case "screen.keepOn":
                guard fields.count == 2, let value = fields["on"] as? NSNumber,
                      CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
                self = .screen(value.boolValue)
            case "camera.scanCode":
                guard fields.count == 1 else { return nil }
                self = .scanCode
            case "location.getCurrent":
                guard fields.count == 2, let raw = fields["accuracy"] as? String,
                      let accuracy = MiniAppLocation.Accuracy(rawValue: raw) else { return nil }
                self = .location(accuracy)
            case "calendar.getEvents":
                guard fields.count == 3, let from = MiniAppCalendar.date(fields["from"]),
                      let to = MiniAppCalendar.date(fields["to"]), to > from,
                      to.timeIntervalSince(from) <= MiniAppCalendar.maxRange else { return nil }
                self = .calendarRead(from, to)
            case "calendar.addEvent":
                guard let draft = MiniAppCalendar.Draft(fields) else { return nil }
                self = .calendarAdd(draft)
            case "photos.save":
                guard let payload = MiniAppPhotoSave.Payload(fields) else { return nil }
                self = .savePhoto(payload)
            default: return nil
            }
        }
    }

    private weak var page: MiniAppPage?
    private let appID: String
    private let vibration: MiniAppServer.PermissionDeclaration?
    private let screen: MiniAppServer.PermissionDeclaration?
    private let camera: MiniAppServer.PermissionDeclaration?
    private let location: MiniAppServer.PermissionDeclaration?
    private let preciseLocation: MiniAppServer.PermissionDeclaration?
    private let calendar: MiniAppServer.PermissionDeclaration?
    private let photos: MiniAppServer.PermissionDeclaration?
    private var photoTask: Task<Void, Never>?
    private var withdrawPhotoConfirmation: (() -> Void)?
    private static var photoSaveInFlight = false
    private var calendarTask: Task<Void, Never>?
    private var editorOwner: UUID?
    private var lastCalendarRead: ContinuousClock.Instant?
    private var locationRead: MiniAppLocation?
    private var scanID: UUID?
    private var scanner: MiniAppCodeScanner?
    private var scanMonitor: Task<Void, Never>?
    private let awakeOwner = UUID()
    private var monitor: Task<Void, Never>?
    private var lastVibration: ContinuousClock.Instant?
    private var committed = false

    init(page: MiniAppPage, app: MiniApp) {
        self.page = page
        appID = app.id
        vibration = MiniAppServer.permissionDeclaration("vibrate", in: app.folder)
        screen = MiniAppServer.permissionDeclaration("screen", in: app.folder)
        camera = MiniAppServer.permissionDeclaration("camera", in: app.folder)
        location = MiniAppServer.permissionDeclaration("location", in: app.folder)
        preciseLocation = MiniAppServer.permissionDeclaration("locationPrecise", in: app.folder)
        calendar = MiniAppServer.permissionDeclaration("calendar", in: app.folder)
        photos = MiniAppServer.permissionDeclaration("photos", in: app.folder)
    }

    var registered: Bool { !capabilities.isEmpty }
    var capabilities: [String] {
        [vibration, screen, MiniAppCodeScanner.supported ? camera : nil, location, preciseLocation, calendar, photos].compactMap { $0?.capability }
    }

    func navigationChanged(committed: Bool) {
        self.committed = committed
        releaseScreen()
        cancelScan()
        cancelLocation()
        cancelCalendar()
        cancelPhotoSave()
    }

    func cancelPhotoSave() {
        photoTask?.cancel()
        withdrawPhotoConfirmation?()
    }

    private func savePhoto(_ payload: MiniAppPhotoSave.Payload, from view: WKWebView,
                           reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        let unavailable = "Photo saving unavailable"
        let allowed: @MainActor () -> Bool = { [weak self, weak view] in
            guard let self, let view, !Task.isCancelled else { return false }
            return self.allows(view, self.photos) && self.page?.mediaGrants?.isAllowed(.photos) == true
                && DshNativeWritePolicyFor("photos") != .blocked
        }
        guard !Self.photoSaveInFlight, allowed() else { reply(nil, unavailable); return }
        Self.photoSaveInFlight = true
        photoTask = Task { [weak self, weak view, appID] in
            defer {
                Self.photoSaveInFlight = false
                self?.photoTask = nil
            }
            guard allowed(), let asset = await MiniAppPhotoSave.Decoder.shared.prepare(payload) else {
                reply(nil, unavailable); return
            }
            defer { asset.removeTemporaryFile() }
            guard allowed(), let view, let presenter = self?.presenter(for: view), let self else { reply(nil, unavailable); return }
            let confirmed = await self.confirmPhotoSave(from: presenter)
            guard allowed() else { reply(nil, unavailable); return }
            guard confirmed else { reply(NSNull(), nil); return }
            var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
            guard status == .authorized || status == .limited, allowed() else { reply(nil, unavailable); return }
            do {
                try await asset.save()
                DshNativeAuditRecord("photos", "save", "miniapp:\(appID)", "")
                if allowed() { reply(["saved": true], nil) }
                else { reply(nil, unavailable) }
            } catch { reply(nil, unavailable) }
        }
    }

    private func confirmPhotoSave(from presenter: UIViewController) async -> Bool {
        await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: String(localized: "把这个文件存进相册？"), message: nil, preferredStyle: .alert)
            var watchdog: Task<Void, Never>?
            var settled = false
            let settle: @MainActor (Bool) -> Void = { [weak self] value in
                guard !settled else { return }
                settled = true
                self?.withdrawPhotoConfirmation = nil
                watchdog?.cancel()
                watchdog = nil
                continuation.resume(returning: value)
            }
            withdrawPhotoConfirmation = { [weak alert] in
                alert?.dismiss(animated: false)
                settle(false)
            }
            alert.addAction(UIAlertAction(title: String(localized: "取消"), style: .cancel) { _ in settle(false) })
            alert.addAction(UIAlertAction(title: String(localized: "保存"), style: .default) { _ in settle(true) })
            presenter.present(alert, animated: true)
            watchdog = Task { [weak alert] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    if alert?.presentingViewController == nil { settle(false); return }
                }
            }
        }
    }

    func cancelCalendar() {
        calendarTask?.cancel()
        if let owner = editorOwner {
            editorOwner = nil
            NativeBridge.shared.cancelEventEditor(owner: owner)
        }
    }

    private func handleCalendar(_ request: Request, view: WKWebView,
                                reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard calendarTask == nil, editorOwner == nil, allows(view, calendar) else {
            reply(nil, "Calendar access unavailable")
            return
        }
        let readAllowed: @MainActor () -> Bool = { [weak self, weak view] in
            guard let self, let view, !Task.isCancelled else { return false }
            return self.allows(view, self.calendar) && self.page?.mediaGrants?.isAllowed(.calendar) == true
        }
        let addAllowed: @MainActor () -> Bool = { [weak self, weak view] in
            guard let self, let view, !Task.isCancelled else { return false }
            return self.allows(view, self.calendar) && DshNativeWritePolicyFor("calendar") != .blocked
        }
        calendarTask = Task { [weak self, weak view, appID] in
            defer { self?.calendarTask = nil }
            let error = "Calendar access unavailable"
            switch request {
            case .calendarRead(let from, let to):
                guard readAllowed(), let self else { reply(nil, error); return }
                let now = ContinuousClock.now
                guard self.lastCalendarRead.map({ now - $0 >= .seconds(1) }) ?? true else {
                    reply(nil, "Wait before requesting another calendar range"); return
                }
                self.lastCalendarRead = now
                let status = EKEventStore.authorizationStatus(for: .event)
                if status == .notDetermined || status == .writeOnly {
                    let store = EKEventStore()
                    guard (try? await store.requestFullAccessToEvents()) == true else { reply(nil, error); return }
                }
                guard readAllowed(), let events = await MiniAppCalendar.Reader.shared.events(from: from, to: to),
                      readAllowed(), EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                    reply(nil, error); return
                }
                DshNativeAuditRecord("calendar", "list", "miniapp:\(appID)", "\(events.count)")
                reply(events.map(\.wire), nil)
            case .calendarAdd(let draft):
                // The editor is the authorization for an individual write; a read grant is never required.
                guard addAllowed() else { reply(nil, error); return }
                let store = EKEventStore()
                if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
                    guard (try? await store.requestWriteOnlyAccessToEvents()) == true else { reply(nil, error); return }
                }
                let status = EKEventStore.authorizationStatus(for: .event)
                guard status == .writeOnly || status == .fullAccess, addAllowed(), let self, let view,
                      let presenter = self.presenter(for: view) else { reply(nil, error); return }
                let owner = UUID()
                self.editorOwner = owner
                NativeBridge.shared.showEventEditor(for: draft.event(in: store), in: store, from: presenter, owner: owner) {
                    [weak self, weak view] action, identifier, failure in
                    if action == DshNativeActionSaved { DshNativeAuditRecord("calendar", "create", "miniapp:\(appID)", "") }
                    guard let self, self.editorOwner == owner else { reply(nil, error); return }
                    self.editorOwner = nil
                    guard let view, self.allows(view, self.calendar), failure == nil else { reply(nil, error); return }
                    if action == DshNativeActionSaved { reply(["id": identifier ?? ""], nil) }
                    else { reply(NSNull(), nil) }
                }
            default: reply(nil, error)
            }
        }
    }

    func cancelLocation() {
        locationRead?.finish(nil)
        locationRead = nil
    }

    private func readLocation(_ view: WKWebView, accuracy: MiniAppLocation.Accuracy,
                              reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        let capability: MiniAppMediaGrants.Capability = accuracy == .precise ? .locationPrecise : .location
        let declaration = accuracy == .precise ? preciseLocation : location
        let allowed: @MainActor () -> Bool = { [weak self, weak view] in
            guard let self, let view else { return false }
            return self.allows(view, declaration) && self.page?.mediaGrants?.isAllowed(capability) == true
        }
        guard allowed() else { reply(nil, "Location permission denied"); return }
        guard locationRead == nil else { reply(nil, "Location access unavailable"); return }
        let request = MiniAppLocation(accuracy: accuracy, isAllowed: allowed) { [weak self] value in
            self?.locationRead = nil
            guard allowed() else { reply(nil, "Location permission denied"); return }
            guard let value else { reply(nil, "Location access unavailable"); return }
            reply(value, nil)
        }
        locationRead = request
        request.start()
    }

    func cancelScan() {
        scanID = nil
        scanMonitor?.cancel()
        scanMonitor = nil
        scanner?.finish(.unavailable)
        scanner = nil
    }

    private func canScan(_ view: WKWebView) -> Bool {
        allows(view, camera) && page?.mediaGrants?.isAllowed(.camera) == true
    }

    private func startScan(_ view: WKWebView, reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard scanID == nil, canScan(view), MiniAppCodeScanner.supported else { reply(nil, "Camera access unavailable"); return }
        let id = UUID()
        scanID = id
        Task { [weak self, weak view] in
            let available = await MiniAppCodeScanner.cameraAvailable()
            guard let self, self.scanID == id else { reply(nil, "Camera access unavailable"); return }
            guard available, let view, self.canScan(view), let presenter = self.presenter(for: view) else {
                self.scanID = nil
                reply(nil, "Camera access unavailable")
                return
            }
            let scanner = MiniAppCodeScanner { [weak self, weak view] outcome in
                guard let self, self.scanID == id else { reply(nil, "Camera access unavailable"); return }
                self.scanID = nil
                self.scanMonitor?.cancel()
                self.scanMonitor = nil
                self.scanner = nil
                guard let view, self.canScan(view) else { reply(nil, "Camera access unavailable"); return }
                switch outcome {
                case .found(let text, let format): reply(["text": text, "format": format], nil)
                case .closed: reply(NSNull(), nil)
                case .unavailable: reply(nil, "Camera access unavailable")
                }
            }
            self.scanner = scanner
            presenter.present(scanner, animated: true)
            self.scanMonitor = Task { [weak self, weak view, weak scanner] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self else { scanner?.finish(.unavailable); return }
                    guard self.scanID == id else { return }
                    guard let view, self.canScan(view), scanner?.presentingViewController != nil else {
                        self.cancelScan()
                        return
                    }
                }
            }
        }
    }

    private func presenter(for view: UIView) -> UIViewController? {
        // Use the controller hosting this view, never the topmost unrelated sheet.
        var responder: UIResponder? = view
        while let item = responder {
            if let controller = item as? UIViewController {
                guard controller.viewIfLoaded?.window === view.window, controller.presentedViewController == nil,
                      !controller.isBeingDismissed, !controller.isBeingPresented else { return nil }
                var ancestor = controller.parent
                while let current = ancestor {
                    guard current.presentedViewController == nil, !current.isBeingDismissed else { return nil }
                    ancestor = current.parent
                }
                return controller
            }
            responder = item.next
        }
        return nil
    }

    func releaseScreen() {
        monitor?.cancel()
        monitor = nil
        ScreenAwake.set(false, owner: awakeOwner)
    }

    private func allows(_ view: WKWebView, _ declaration: MiniAppServer.PermissionDeclaration?) -> Bool {
        committed && page?.webView === view && view.window?.windowScene?.activationState == .foregroundActive
            && view.url?.scheme == MiniAppServer.scheme && view.url?.host() == appID && declaration?.isCurrent() == true
    }

    private func keepAwake(_ view: WKWebView) {
        guard monitor == nil else { return }
        ScreenAwake.set(true, owner: awakeOwner)
        monitor = Task { [weak self, weak view, awakeOwner] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self else { ScreenAwake.set(false, owner: awakeOwner); return }
                guard let view, self.allows(view, self.screen) else { self.releaseScreen(); return }
            }
        }
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                           replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        MainActor.assumeIsolated {
            let origin = message.frameInfo.securityOrigin
            guard let view = message.webView, origin.port == 0,
                  MiniAppServer.acceptsPageMessage(appId: appID, isMainFrame: message.frameInfo.isMainFrame,
                                                   scheme: origin.protocol, host: origin.host),
                  let request = Request(message.body) else { replyHandler(nil, "Invalid device request"); return }
            switch request {
            case .savePhoto(let payload):
                savePhoto(payload, from: view, reply: replyHandler)
                return
            case .calendarRead, .calendarAdd:
                handleCalendar(request, view: view, reply: replyHandler)
                return
            case .location(let accuracy):
                readLocation(view, accuracy: accuracy, reply: replyHandler)
                return
            case .scanCode:
                startScan(view, reply: replyHandler)
                return
            case .screen(let on):
                guard allows(view, screen) else { replyHandler(nil, "Screen access unavailable"); return }
                if on { keepAwake(view) } else { releaseScreen() }
            case .short, .long:
                guard allows(view, vibration) else { replyHandler(nil, "Vibration unavailable"); return }
                let now = ContinuousClock.now
                if lastVibration.map({ now - $0 >= .milliseconds(500) }) ?? true {
                    lastVibration = now
                    switch request {
                    case .short(let style):
                        let feedback: UIImpactFeedbackGenerator.FeedbackStyle = style == "light" ? .light : style == "heavy" ? .heavy : .medium
                        UIImpactFeedbackGenerator(style: feedback).impactOccurred()
                    case .long: AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                    case .screen, .scanCode, .location, .calendarRead, .calendarAdd, .savePhoto: break
                    }
                }
            }
            replyHandler(NSNull(), nil)
        }
    }
}
