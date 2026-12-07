import AudioToolbox
import CoreFoundation
import Foundation
import UIKit
import WebKit

@MainActor
final class MiniAppDeviceMessages: NSObject, WKScriptMessageHandlerWithReply {
    enum Request: Equatable {
        case short(String), long, screen(Bool)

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
            default: return nil
            }
        }
    }

    private weak var page: MiniAppPage?
    private let appID: String
    private let vibration: MiniAppServer.PermissionDeclaration?
    private let screen: MiniAppServer.PermissionDeclaration?
    private let awakeOwner = UUID()
    private var monitor: Task<Void, Never>?
    private var lastVibration: ContinuousClock.Instant?
    private var committed = false

    init(page: MiniAppPage, app: MiniApp) {
        self.page = page
        appID = app.id
        vibration = MiniAppServer.permissionDeclaration("vibrate", in: app.folder)
        screen = MiniAppServer.permissionDeclaration("screen", in: app.folder)
    }

    var registered: Bool { vibration != nil || screen != nil }
    var capabilities: [String] { [vibration, screen].compactMap { $0?.capability } }

    func navigationChanged(committed: Bool) {
        self.committed = committed
        releaseScreen()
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
                    case .screen: break
                    }
                }
            }
            replyHandler(NSNull(), nil)
        }
    }
}
