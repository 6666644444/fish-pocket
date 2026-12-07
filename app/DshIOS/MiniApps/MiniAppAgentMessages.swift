import Foundation
import Observation
import UIKit
import WebKit

/// A grant belongs to one foreground document, with permission declared in the
/// published manifest. The page can neither mint grants nor select an engine.
@MainActor @Observable
final class MiniAppAgentMessages: NSObject, WKScriptMessageHandlerWithReply {
    private weak var page: MiniAppPage?
    private let app: MiniApp
    private let declared: MiniAppServer.PermissionDeclaration?
    private var grant: UUID?
    private var committed = false
    private var documentID = UUID()
    @ObservationIgnored private var pending: Task<Void, Never>?

    init(page: MiniAppPage, app: MiniApp) {
        self.page = page
        self.app = app
        declared = MiniAppServer.permissionDeclaration("agent", in: app.folder)
    }

    var registered: Bool { declared != nil }
    var isAllowed: Bool { grant != nil && declaration != nil }
    private var declaration: MiniAppServer.PermissionDeclaration? {
        guard committed, let declared, declared.isCurrent() else { return nil }
        return declared
    }

    struct Review {
        let declaration: MiniAppServer.PermissionDeclaration
        fileprivate let documentID: UUID
    }

    var review: Review? {
        declaration.map { Review(declaration: $0, documentID: documentID) }
    }

    func allow(_ reviewed: Review) {
        guard let view = page?.webView, let window = view.window, window.windowScene?.activationState == .foregroundActive,
              view.url?.scheme == MiniAppServer.scheme, view.url?.host() == app.id,
              declaration == reviewed.declaration, documentID == reviewed.documentID else { return }
        revoke()
        grant = UUID()
    }

    func navigationChanged(committed: Bool) {
        revoke()
        documentID = UUID()
        self.committed = committed
    }

    func revoke() {
        grant = nil
        pending?.cancel()
    }

    struct Request {
        enum Method: String { case start, run, sessions, open }
        let method: Method
        let prompt: String?
        let session: String?
        let statusID: String?

        init?(_ body: Any) {
            guard let fields = body as? [String: Any], Set(fields.keys).isSubset(of: ["method", "prompt", "session", "statusID"]),
                  let name = fields["method"] as? String, let method = Method(rawValue: name) else { return nil }
            self.method = method
            if let raw = fields["statusID"] {
                guard method == .run, let id = raw as? String, !id.isEmpty, id.utf8.count <= 16,
                      id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                statusID = id
            } else { statusID = nil }
            if let raw = fields["session"], !(raw is NSNull) {
                guard let id = raw as? String, !id.isEmpty, id.utf16.count <= 160 else { return nil }
                session = id
            } else { session = nil }
            switch method {
            case .run, .start:
                guard let text = fields["prompt"] as? String, text.utf16.count <= 12_000 else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                prompt = trimmed
            case .sessions, .open:
                guard fields["prompt"] == nil,
                      method == .open ? session != nil : fields["session"] == nil else { return nil }
                prompt = nil
            }
        }
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                           replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        MainActor.assumeIsolated {
            let origin = message.frameInfo.securityOrigin
            guard let view = page?.webView, message.webView === view, origin.port == 0,
                  MiniAppServer.acceptsPageMessage(appId: app.id, isMainFrame: message.frameInfo.isMainFrame,
                                                   scheme: origin.protocol, host: origin.host),
                  let grant, isAllowed else { replyHandler(nil, "Agent access not granted"); return }
            guard let request = Request(message.body) else { replyHandler(nil, "Invalid Agent request"); return }
            guard pending == nil else { replyHandler(nil, "Another Agent request is in progress"); return }

            pending = Task { [weak self, weak view] in
                guard let self else { replyHandler(nil, "Agent access not granted"); return }
                defer { self.pending = nil }
                do {
                    let admission = MiniAppAgentAdmission(app: self.app, registry: .shared,
                        currentEngine: { EngineConnection.shared.app }, checkPageGrant: { [weak self, weak view] in
                            guard let self, let view, self.page?.webView === view, self.grant == grant, self.isAllowed,
                                  view.window?.windowScene?.activationState == .foregroundActive,
                                  view.url?.scheme == MiniAppServer.scheme, view.url?.host() == self.app.id else {
                                throw MiniAppAgentAdmission.Refused()
                            }
                        })
                    let result: JSON
                    switch request.method {
                    case .sessions:
                        result = try admission.sessions()
                    case .open:
                        guard let id = request.session, let view, let publication = self.declaration else {
                            throw MiniAppAgentAdmission.Refused()
                        }
                        let target = try await admission.prepare(continuing: id)
                        try admission.validate(target)
                        guard MiniAppPresenter.close(from: view, then: {
                            guard publication.isCurrent(), (try? admission.validateOwnership(target)) != nil else { return }
                            LinkInbox.shared.request = LinkRequest(link: .session(target.sessionID))
                        }) else { throw MiniAppAgentAdmission.Refused() }
                        self.revoke()
                        result = .null
                    case .start, .run:
                        guard let prompt = request.prompt else { throw MiniAppAgentAdmission.Refused() }
                        let target = try await admission.prepare(continuing: request.session)
                        let requestID = UUID().uuidString.lowercased()
                        let text = prompt + "\n\n[Mini App: \(self.app.id); folder: \(self.app.enginePath)]"
                        try await admission.dispatch(target, content: [["type": "text", "text": .string(text)]], requestID: requestID)
                        var fields: [String: JSON] = ["session": .string(target.sessionID)]
                        if request.method == .run {
                            try admission.validate(target)
                            if let statusID = request.statusID, let view {
                                // Do not send identifiers or model text. A pending evaluation does
                                // not delay the turn, and a later caller cannot use it for routing.
                                view.evaluateJavaScript("window.__fireflyMiniAppAgentStatus?.('\(statusID)', 'submitted')", completionHandler: nil)
                            }
                            fields["reply"] = .string(try await admission.reply(target, requestID: requestID))
                        }
                        try admission.validate(target)
                        result = .object(fields)
                    }
                    replyHandler(String(decoding: try JSONEncoder().encode(result), as: UTF8.self), nil)
                } catch {
                    replyHandler(nil, "Agent request unavailable")
                }
            }
        }
    }
}
