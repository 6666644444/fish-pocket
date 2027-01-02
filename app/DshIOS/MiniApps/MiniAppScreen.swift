import SwiftUI
import WebKit

/// Opens an app of 我的应用 full screen over whatever is in front: a chat, a sheet, or the
/// startup screen when a widget launched the app (an app needs no engine).
@MainActor
enum MiniAppPresenter {
    private static weak var current: UIViewController?

    static func open(_ id: String) {
        guard let app = MiniAppStore.shared.app(id) else {
            Haptics.warning()
            return
        }
        func present(tries: Int = 10) {
            // A cold launch from a widget: the window may not be up yet.
            guard let top = topController() else {
                if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { present(tries: tries - 1) } }
                return
            }
            let controller = UIHostingController(rootView: MiniAppScreen(app: app, close: { close() }))
            controller.modalPresentationStyle = .fullScreen
            current = controller
            top.present(controller, animated: true)
        }
        if let current, current.presentingViewController != nil {
            current.dismiss(animated: false) { present() }
        } else {
            present()
        }
    }

    static func close(then next: (() -> Void)? = nil) {
        guard let current, current.presentingViewController != nil else { next?(); return }
        current.dismiss(animated: true, completion: next)
    }

    static func close(from view: UIView, then next: @escaping () -> Void) -> Bool {
        guard let current, let hostView = current.viewIfLoaded, view.isDescendant(of: hostView),
              let scene = view.window?.windowScene, scene.activationState == .foregroundActive,
              current.presentingViewController != nil, !current.isBeingDismissed else { return false }
        current.dismiss(animated: true) { [weak scene] in
            guard Self.current === current, scene?.activationState == .foregroundActive else { return }
            next()
        }
        return true
    }

    /// Close the app and start a new conversation with `draft` in the composer.
    static func askAgent(_ draft: String, whileAuthorized: @escaping () -> Bool = { true }) {
        close {
            guard whileAuthorized() else { return }
            LinkInbox.shared.request = LinkRequest(link: .new(draft: draft))
        }
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard var top = scene?.keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    static func editDraft(_ app: MiniApp) -> String {
        // The path is followed by a space: a `/` token at the end of the draft opens the command menu.
        String(localized: "修改 \(app.enginePath) 里的 Mini App「\(app.name)」：")
    }

    static func fixDraft(_ app: MiniApp, error: String) -> String {
        String(localized: "\(app.enginePath) 里的 Mini App「\(app.name)」运行时出错了：\n\n\(error)\n\n帮我修好。")
    }
}

struct MiniAppScreen: View {
    let app: MiniApp
    let close: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var page = MiniAppPage()
    @State private var publication: MiniAppPublisher.Outcome?
    @State private var addingToHome = false
    @State private var agentDraft: MiniAppAgentDraft?
    @State private var mediaReview: MiniAppServer.PermissionDeclaration?
    @State private var agentReview: MiniAppAgentMessages.Review?
    @State private var reloadID = 0

    var body: some View {
        NavigationStack {
            ZStack {
                if publication == .ready {
                    MiniAppWebView(page: page, app: app, requestDraft: { draft in
                        if agentDraft == nil { agentDraft = draft }
                    })
                    .id(reloadID)
                } else if let problem = launchProblem {
                    ContentUnavailableView {
                        Label("运行出错", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(verbatim: problem)
                    } actions: {
                        Button("重新载入", action: reload)
                        if case .compilationFailed = publication {
                            Button("让 Agent 修复") {
                                MiniAppPresenter.askAgent(MiniAppPresenter.fixDraft(app, error: problem))
                            }
                        }
                    }
                } else { Color(uiColor: .systemBackground) }
            }
                .task(id: reloadID) {
                    guard publication == nil else { return }
                    let result = await MiniAppPublisher.shared.publish(app, agentBusy: MiniAppPublisher.agentBusy)
                    guard !Task.isCancelled else { return }
                    publication = result
                }
                // Down to the screen's edge: the page's own background fills the home indicator's strip.
                // From iOS 26 up under the bar too: the page scrolls beneath the system's see-through
                // bar and softens there, as the app's own pages do. Before, the bar stays solid.
                .ignoresSafeArea(.container, edges: Self.underBar ? .vertical : .bottom)
                .background(page.backdrop ?? Color(uiColor: .systemBackground))
                // The app's icon until its page is in: the web view's own start is a blank screen.
                .overlay {
                    if !page.loaded, launchProblem == nil {
                        ZStack {
                            Color(uiColor: .systemBackground)
                            MiniAppIcon(app, size: 76)
                        }
                        .ignoresSafeArea(.container, edges: Self.underBar ? .vertical : .bottom)
                        .transition(.opacity)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let error = page.error { errorBanner(error) }
                }
                .navigationTitle(app.name)
                .toolbarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Menu {
                            Button("重新载入", systemImage: "arrow.clockwise", action: reload)
                            ForEach(MiniAppMediaGrants.Capability.allCases) { capability in
                                if let grants = page.mediaGrants, !grants.isAllowed(capability),
                                   let declaration = grants.declaration(capability) {
                                    Button {
                                        mediaReview = declaration
                                    } label: {
                                        Label(mediaTitle(capability), systemImage: "shield")
                                    }
                                }
                            }
                            if page.mediaGrants?.hasGrantedAccess == true {
                                Button("miniapp.media.revoke", systemImage: "xmark.shield", action: page.stopMedia)
                            }
                            if let agent = page.agentMessages {
                                if agent.isAllowed {
                                    Button("miniapp.agent.revoke", systemImage: "xmark.shield", action: agent.revoke)
                                } else if let review = agent.review {
                                    Button("miniapp.agent.grant", systemImage: "shield") { agentReview = review }
                                }
                            }
                            Button("让 Agent 修改", systemImage: "wand.and.stars") { MiniAppPresenter.askAgent(MiniAppPresenter.editDraft(app)) }
                            Button("添加到主屏幕", systemImage: "plus.square.on.square") { addingToHome = true }
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .accessibilityLabel("更多")
                        Button(action: close) { Image(systemName: "xmark") }
                            .accessibilityLabel("关闭")
                    }
                }
        }
        .sheet(isPresented: $addingToHome) { AddToHomeScreenSheet(target: .miniApp(app)) }
        .alert("让 Agent 帮忙", isPresented: Binding(get: { agentDraft != nil }, set: { if !$0 { agentDraft = nil } }), presenting: agentDraft) { draft in
            Button("继续") {
                guard draft.permission.isCurrent() else { return }
                MiniAppPresenter.askAgent(draft.text, whileAuthorized: {
                    draft.permission.isCurrent()
                })
            }
            Button("取消", role: .cancel) {}
        } message: { draft in
            Text(verbatim: draft.text)
        }
        .alert("权限", isPresented: Binding(get: { mediaReview != nil }, set: { if !$0 { mediaReview = nil } }), presenting: mediaReview) { declaration in
            Button("允许") {
                guard scenePhase == .active,
                      let capability = MiniAppMediaGrants.Capability(rawValue: declaration.capability) else { return }
                page.mediaGrants?.allow(capability, reviewed: declaration)
            }
            Button("取消", role: .cancel) {}
        } message: { declaration in
            if let capability = MiniAppMediaGrants.Capability(rawValue: declaration.capability) {
                Text(verbatim: "\(app.name) · \(mediaTitle(capability))\n\n\(declaration.reason)")
            }
        }
        .alert("miniapp.agent.grant", isPresented: Binding(get: { agentReview != nil }, set: { if !$0 { agentReview = nil } }), presenting: agentReview) { review in
            Button("允许") { page.agentMessages?.allow(review) }
            Button("取消", role: .cancel) {}
        } message: { review in
            Text("miniapp.agent.scope") + Text(verbatim: "\n\n\(app.name) · \(review.declaration.reason)")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { page.deviceMessages?.releaseScreen() }
            if phase == .background {
                mediaReview = nil
                agentReview = nil
                page.stopMedia()
                page.agentMessages?.revoke()
            }
        }
    }

    private func mediaTitle(_ capability: MiniAppMediaGrants.Capability) -> String {
        switch capability {
        case .camera: String(localized: "相机")
        case .microphone: String(localized: "miniapp.media.microphone")
        case .location: String(localized: "miniapp.location.approximate")
        case .locationPrecise: String(localized: "miniapp.location.precise")
        case .calendar: String(localized: "日历")
        case .photos: String(localized: "照片")
        }
    }

    private var launchProblem: String? {
        switch publication {
        case .sourceUnavailable: String(localized: "miniapp.open.source")
        case .compilationFailed(let file): String(localized: "miniapp.open.compile") + "\n" + file
        case .writeFailed: String(localized: "miniapp.open.write")
        case .ready, nil: nil
        }
    }

    private func reload() {
        agentDraft = nil
        mediaReview = nil
        agentReview = nil
        page.reset()
        publication = nil
        reloadID += 1
    }

    private static var underBar: Bool {
        if #available(iOS 26.0, *) { true } else { false }
    }

    private func errorBanner(_ error: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("运行出错").font(.subheadline.weight(.semibold))
                    Text(error).font(.footnote).foregroundStyle(Palette.secondary).lineLimit(3)
                }
                Spacer(minLength: 0)
                Button { withAnimation { page.error = nil } } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(Palette.secondary).hitTarget()
                }
                .accessibilityLabel("关闭")
            }
            Button {
                MiniAppPresenter.askAgent(MiniAppPresenter.fixDraft(app, error: page.errors.joined(separator: "\n")))
            } label: {
                Label("让 Agent 修复", systemImage: "wand.and.stars").font(.subheadline.weight(.medium)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .inkTint()
            .foregroundStyle(Palette.onInk)
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(12)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// What the page reported, and a way to reload it.
@MainActor @Observable
final class MiniAppPage {
    /// The latest error, shown until dismissed; nil once the user closes the banner.
    var error: String?
    /// The page has loaded (the launch screen goes).
    var loaded = false
    /// The page's own background, as WebKit reads it: what shows beside the page where it keeps
    /// clear of the screen's edges (a phone on its side, iPhone Duo's column of system buttons).
    var backdrop: Color?
    /// Every error since the page loaded, for the agent.
    private(set) var errors: [String] = []
    @ObservationIgnored weak var webView: WKWebView?
    var mediaGrants: MiniAppMediaGrants?
    var agentMessages: MiniAppAgentMessages?
    var deviceMessages: MiniAppDeviceMessages?

    func report(_ message: String) {
        guard !errors.contains(message) else { return }
        if errors.count < 10 { errors.append(message) }
        withAnimation { error = message }
    }

    func reset() {
        stopMedia()
        mediaGrants = nil
        agentMessages?.navigationChanged(committed: false)
        agentMessages = nil
        deviceMessages?.navigationChanged(committed: false)
        deviceMessages = nil
        errors = []
        error = nil
        loaded = false
        backdrop = nil
        webView = nil
    }

    func stopMedia() {
        mediaGrants?.revokeAll()
        deviceMessages?.cancelScan()
        deviceMessages?.cancelLocation()
        deviceMessages?.cancelCalendar()
        deviceMessages?.cancelPhotoSave()
        webView?.setCameraCaptureState(.none) {}
        webView?.setMicrophoneCaptureState(.none) {}
    }
}

/// The app's page in a web view of its own: its own storage, nothing of the user's sign-ins,
/// and no way to the engine on this phone. It may use the network.
struct MiniAppAgentDraft {
    let text: String
    let permission: MiniAppServer.PermissionDeclaration
}

struct MiniAppWebView: UIViewRepresentable {
    let page: MiniAppPage
    let app: MiniApp
    let requestDraft: (MiniAppAgentDraft) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(page: page, app: app, requestDraft: requestDraft) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = Self.configuration(app: app, coordinator: context.coordinator)
        let view = PageWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        #if DEBUG
        view.isInspectable = true
        #endif
        page.webView = view
        page.mediaGrants = context.coordinator.mediaGrants
        page.agentMessages = context.coordinator.agentMessages
        page.deviceMessages = context.coordinator.deviceMessages
        context.coordinator.backdrop = view.observe(\.underPageBackgroundColor, options: [.initial, .new]) { [weak page] view, _ in
            MainActor.assumeIsolated { page?.backdrop = Color(uiColor: view.underPageBackgroundColor) }
        }
        let url = URL(string: "\(MiniAppServer.scheme)://\(app.id)/")!
        Task { [weak page, weak view] in
            let rules = await LocalNetworkRules.list
            guard let view, page?.webView === view else { return }
            if let rules { configuration.userContentController.add(rules) }
            view.load(URLRequest(url: url))
        }
        return view
    }

    @MainActor static func configuration(app: MiniApp, coordinator: Coordinator,
                                         dataStore: WKWebsiteDataStore? = nil,
                                         sourceFolder: @escaping (String) -> URL? = MiniAppStore.folder) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore ?? WKWebsiteDataStore(forIdentifier: app.dataStoreId)
        configuration.setURLSchemeHandler(MiniAppServer(app: app, sourceFolder: sourceFolder), forURLScheme: MiniAppServer.scheme)
        configuration.userContentController.add(coordinator.messages, name: MiniAppServer.messageName)
        configuration.userContentController.addScriptMessageHandler(coordinator.storageMessages, contentWorld: .page,
                                                                    name: MiniAppServer.storageMessageName)
        if coordinator.deviceMessages.registered {
            configuration.userContentController.addScriptMessageHandler(coordinator.deviceMessages, contentWorld: .page,
                                                                        name: MiniAppServer.deviceMessageName)
        }
        configuration.userContentController.addUserScript(WKUserScript(source: MiniAppServer.sdkSource(deviceCapabilities: coordinator.deviceMessages.capabilities),
                                                                         injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addUserScript(WKUserScript(source: MiniAppServer.geolocationAPI,
                                                                         injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if coordinator.agentMessages.registered {
            configuration.userContentController.addScriptMessageHandler(coordinator.agentMessages, contentWorld: .page,
                                                                        name: MiniAppServer.agentMessageName)
        }
        if coordinator.draftAllowed {
            configuration.userContentController.add(coordinator.messages, name: MiniAppServer.draftMessageName)
            configuration.userContentController.addUserScript(WKUserScript(source: MiniAppServer.draftAPI,
                                                                             injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        return configuration
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        // Invalidate this exact view before any delayed load or bridge callback can use it.
        if let page = coordinator.messages.page, page.webView === view {
            page.webView = nil
            page.mediaGrants = nil
            page.agentMessages = nil
            page.deviceMessages = nil
        }
        coordinator.mediaGrants.revokeAll()
        coordinator.agentMessages.navigationChanged(committed: false)
        coordinator.deviceMessages.navigationChanged(committed: false)
        view.setCameraCaptureState(.none) {}
        view.setMicrophoneCaptureState(.none) {}
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
        coordinator.backdrop = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: MiniAppServer.messageName)
        view.configuration.userContentController.removeScriptMessageHandler(forName: MiniAppServer.storageMessageName, contentWorld: .page)
        if coordinator.agentMessages.registered {
            view.configuration.userContentController.removeScriptMessageHandler(forName: MiniAppServer.agentMessageName, contentWorld: .page)
        }
        if coordinator.deviceMessages.registered {
            view.configuration.userContentController.removeScriptMessageHandler(forName: MiniAppServer.deviceMessageName, contentWorld: .page)
        }
        if coordinator.draftAllowed {
            view.configuration.userContentController.removeScriptMessageHandler(forName: MiniAppServer.draftMessageName)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let messages: Messages
        let storageMessages: StorageMessages
        let agentMessages: MiniAppAgentMessages
        let deviceMessages: MiniAppDeviceMessages
        let appId: String
        let draftAllowed: Bool
        let mediaGrants: MiniAppMediaGrants
        /// Follows the page's background for `MiniAppPage.backdrop`, while the web view lives.
        var backdrop: NSKeyValueObservation?

        @MainActor init(page: MiniAppPage, app: MiniApp, requestDraft: @escaping (MiniAppAgentDraft) -> Void) {
            let permission = MiniAppServer.permissionDeclaration("agentDraft", in: app.folder)
            draftAllowed = permission != nil
            messages = Messages(page: page, app: app, permission: permission, requestDraft: requestDraft)
            storageMessages = StorageMessages(page: page, app: app)
            agentMessages = MiniAppAgentMessages(page: page, app: app)
            deviceMessages = MiniAppDeviceMessages(page: page, app: app)
            appId = app.id
            mediaGrants = MiniAppMediaGrants(app: app)
        }

        final class StorageMessages: NSObject, WKScriptMessageHandlerWithReply {
            private weak var page: MiniAppPage?
            private let app: MiniApp
            private let publication: String?
            private var changes = MiniAppStorageChanges()

            init(page: MiniAppPage, app: MiniApp) {
                self.page = page
                self.app = app
                self.publication = MiniAppServer.publication(in: app.folder)
            }

            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                       replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
                MainActor.assumeIsolated {
                    let frame = message.frameInfo
                    let origin = frame.securityOrigin
                    guard let view = page?.webView, message.webView === view,
                          MiniAppServer.acceptsPageMessage(appId: app.id, isMainFrame: frame.isMainFrame,
                                                           scheme: origin.protocol, host: origin.host),
                          let publication, MiniAppServer.publication(in: app.folder) == publication else {
                        replyHandler(nil, "Storage unavailable for this page")
                        return
                    }
                    do {
                        replyHandler(try changes.reply(to: message.body, storage: MiniAppStorage(appFolder: app.folder)), nil)
                    } catch {
                        replyHandler(nil, "Storage request refused")
                    }
                }
            }
        }

        /// The content controller keeps its handlers: this one holds the page weakly.
        final class Messages: NSObject, WKScriptMessageHandler {
            weak var page: MiniAppPage?
            private let app: MiniApp
            private let permission: MiniAppServer.PermissionDeclaration?
            private let requestDraft: (MiniAppAgentDraft) -> Void

            init(page: MiniAppPage, app: MiniApp, permission: MiniAppServer.PermissionDeclaration?, requestDraft: @escaping (MiniAppAgentDraft) -> Void) {
                self.page = page
                self.app = app
                self.permission = permission
                self.requestDraft = requestDraft
            }

            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
                let frame = message.frameInfo
                let origin = frame.securityOrigin
                guard MiniAppServer.acceptsPageMessage(appId: app.id, isMainFrame: frame.isMainFrame,
                                                        scheme: origin.protocol, host: origin.host),
                      let text = message.body as? String, !text.isEmpty, text.utf16.count <= 2_000 else { return }
                MainActor.assumeIsolated {
                    guard let page, let activeView = page.webView, message.webView === activeView else { return }
                    if message.name == MiniAppServer.draftMessageName {
                        if let permission, permission.isCurrent(),
                           let draft = MiniAppServer.agentDraft(text) {
                            requestDraft(MiniAppAgentDraft(text: draft, permission: permission))
                        }
                    } else if message.name == MiniAppServer.messageName {
                        page.report(text)
                    }
                }
            }
        }

        /// The app's own pages stay here; a web page opens over it in Safari, and other links
        /// (mail, phone) go to the system. Frames may load anything.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { return decisionHandler(.cancel) }
            if url.scheme == MiniAppServer.scheme {
                return decisionHandler(url.host() == appId ? .allow : .cancel)
            }
            if action.targetFrame?.isMainFrame == false || url.scheme == "about" || url.scheme == "data" || url.scheme == "blob" {
                return decisionHandler(.allow)
            }
            decisionHandler(.cancel)
            if url.scheme == "http" || url.scheme == "https" { InAppSafari.open(url) } else { UIApplication.shared.open(url) }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url, url.scheme == "http" || url.scheme == "https" { InAppSafari.open(url) }
            return nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            MainActor.assumeIsolated {
                agentMessages.navigationChanged(committed: false)
                deviceMessages.navigationChanged(committed: false)
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            MainActor.assumeIsolated {
                let committed = webView.url?.scheme == MiniAppServer.scheme && webView.url?.host() == appId
                agentMessages.navigationChanged(committed: committed)
                deviceMessages.navigationChanged(committed: committed)
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            MainActor.assumeIsolated {
                if let page = messages.page, page.webView === webView { page.stopMedia() }
                agentMessages.navigationChanged(committed: false)
                deviceMessages.navigationChanged(committed: false)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // A moment for the modules the page imports to run and draw.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak webView] in
                guard let webView, let page = self?.messages.page, page.webView === webView, !page.loaded else { return }
                withAnimation(.easeOut(duration: 0.2)) { page.loaded = true }
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            guard ns.code != NSURLErrorCancelled else { return }
            MainActor.assumeIsolated {
                guard let page = messages.page, page.webView === webView else { return }
                page.loaded = true
                page.report(error.localizedDescription)
            }
        }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
            MainActor.assumeIsolated {
                let requested: Set<MiniAppMediaGrants.Capability>
                switch type {
                case .camera: requested = [.camera]
                case .microphone: requested = [.microphone]
                case .cameraAndMicrophone: requested = [.camera, .microphone]
                @unknown default: requested = []
                }
                let source = frame.securityOrigin
                guard messages.page?.webView === webView,
                      webView.window?.windowScene?.activationState == .foregroundActive,
                      origin.protocol == source.protocol, origin.host == source.host,
                      MiniAppServer.acceptsPageMessage(appId: appId, isMainFrame: frame.isMainFrame,
                                                       scheme: source.protocol, host: source.host),
                      mediaGrants.permits(requested) else { return decisionHandler(.deny) }
                decisionHandler(.prompt)
            }
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "好"), style: .default) { _ in completionHandler() })
            present(alert, from: webView) ?? completionHandler()
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "取消"), style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: String(localized: "好"), style: .default) { _ in completionHandler(true) })
            present(alert, from: webView) ?? completionHandler(false)
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: String(localized: "取消"), style: .cancel) { _ in completionHandler(nil) })
            alert.addAction(UIAlertAction(title: String(localized: "好"), style: .default) { [weak alert] _ in completionHandler(alert?.textFields?.first?.text ?? "") })
            present(alert, from: webView) ?? completionHandler(nil)
        }

        /// Nil when there is nothing to present from.
        private func present(_ alert: UIAlertController, from view: UIView) -> Void? {
            var responder: UIResponder? = view
            while let next = responder?.next, !(next is UIViewController) { responder = next }
            guard var controller = responder?.next as? UIViewController else { return nil }
            while let presented = controller.presentedViewController, !presented.isBeingDismissed { controller = presented }
            controller.present(alert, animated: true)
            return ()
        }
    }
}

/// The web view where it runs up under the title bar (iOS 26 on): the page starts below the bar and
/// scrolls beneath it, and a screen's height to the page (`100dvh`) is what shows below the bar.
/// WebKit does this itself for a page that leaves the screen's edges to it. One that takes them
/// (`viewport-fit=cover`, as the page around `App.jsx` does, so that it can pad for the home
/// indicator) is laid out from the very top, so here the bar is declared as covering the page:
/// the page's sizes and `env(safe-area-inset-top)` then leave it out, and the scroll view is
/// inset to match, which WebKit leaves to its owner.
private final class PageWebView: WKWebView, UIScrollViewDelegate {
    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        scrollView.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        clearTheBar()
    }

    /// WebKit starts or stops insetting the page itself once it has read the page's viewport,
    /// some time after the page loads.
    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        clearTheBar()
    }

    func clearTheBar() {
        guard #available(iOS 26.0, *) else { return }
        // WebKit sets this to `.always` while it insets the page itself.
        let top = scrollView.contentInsetAdjustmentBehavior == .never ? safeAreaInsets.top : 0
        guard obscuredContentInsets.top != top else { return }
        let atTop = scrollView.contentOffset.y <= -scrollView.contentInset.top
        obscuredContentInsets = UIEdgeInsets(top: top, left: 0, bottom: 0, right: 0)
        scrollView.contentInset.top = top
        scrollView.verticalScrollIndicatorInsets.top = top
        if atTop { scrollView.contentOffset.y = -top }
    }
}

/// Blocks requests to this phone itself (localhost, 127.x, ::1): servers the engine and its
/// plugins run there are not an app's business.
@MainActor
private enum LocalNetworkRules {
    private static var compiled: Task<WKContentRuleList?, Never>?

    static var list: WKContentRuleList? {
        get async {
            if compiled == nil {
                compiled = Task {
                    let filters = [#"^[a-z]+://localhost[:/]"#, #"^[a-z]+://127\.[0-9.]+[:/]"#, #"^[a-z]+://\[::1\][:/]"#, #"^[a-z]+://0\.0\.0\.0[:/]"#]
                    let rules = filters.map { ["trigger": ["url-filter": $0], "action": ["type": "block"]] }
                    guard let data = try? JSONSerialization.data(withJSONObject: rules) else { return nil }
                    return try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "fishapp-local-network", encodedContentRuleList: String(decoding: data, as: UTF8.self))
                }
            }
            return await compiled?.value
        }
    }
}

/// Puts an app on the home screen (`HomeScreenShortcut`), its icon drawn as the 应用 tab draws it.
@MainActor
enum MiniAppHomeScreen {
    static func add(_ app: MiniApp) {
        let icon = ZStack {
            Rectangle().fill(Color(miniApp: app.color).gradient)
            if let picture = app.iconImage.flatMap({ UIImage(contentsOfFile: $0.path) }) {
                Image(uiImage: picture).resizable().scaledToFill()
            } else {
                Text(verbatim: app.icon).font(.system(size: 90))
            }
        }
        HomeScreenShortcut.add(name: app.name, items: [
            URLQueryItem(name: "id", value: app.id),
            URLQueryItem(name: "color", value: String(app.color.drop { $0 == "#" })),
        ], icon: icon)
    }
}
