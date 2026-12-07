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
        enum Method: String { case start, run }
        let method: Method
        let prompt: String
        let session: String?

        init?(_ body: Any) {
            guard let fields = body as? [String: Any], Set(fields.keys).isSubset(of: ["method", "prompt", "session"]),
                  let name = fields["method"] as? String, let method = Method(rawValue: name),
                  let prompt = fields["prompt"] as? String, prompt.utf16.count <= 12_000 else { return nil }
            let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            self.method = method
            self.prompt = text
            if let raw = fields["session"], !(raw is NSNull) {
                guard let id = raw as? String, !id.isEmpty, id.utf16.count <= 160 else { return nil }
                session = id
            } else { session = nil }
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
                    let target = try await admission.prepare(continuing: request.session)
                    let requestID = UUID().uuidString.lowercased()
                    // Only these native fields determine where the prompt goes.
                    let text = request.prompt + "\n\n[Mini App: \(self.app.id); folder: \(self.app.enginePath)]"
                    try await admission.dispatch(target, content: [["type": "text", "text": .string(text)]], requestID: requestID)
                    var result: [String: String] = ["session": target.sessionID]
                    if request.method == .run { result["reply"] = try await admission.reply(target, requestID: requestID) }
                    try admission.validate(target)
                    replyHandler(String(decoding: try JSONEncoder().encode(result), as: UTF8.self), nil)
                } catch {
                    replyHandler(nil, "Agent request unavailable")
                }
            }
        }
    }
}
