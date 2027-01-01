import SwiftUI
import WebKit

/// The `html` part of a view card: markup a Bot wrote, for what the other parts cannot draw.
/// It runs shut in: its own page with no address, a policy ahead of the markup that blocks
/// every network request, nothing kept, and no way to leave the page or reach the app.
struct BotHTMLBlock: View {
    let html: String
    let summary: String
    let height: Double?
    @State private var measured: CGFloat = 0
    @State private var status = LoadStatus.loading
    @State private var attempt = UUID()
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.fishCardWitness) private var witness

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Sandbox(content: Content(html: html, dark: scheme == .dark), height: $measured, status: $status,
                    active: phase == .active, witness: witness)
                .id(attempt)
                .frame(height: max(24, min(height.map { CGFloat($0) } ?? measured, 480)))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityLabel(summary)
                .overlay {
                    if status == .loading { LoadingHint().allowsHitTesting(false) }
                }
            if status == .failed {
                Button("重新加载", systemImage: "arrow.clockwise") {
                    status = .loading
                    attempt = UUID()
                }
                .buttonStyle(.bordered)
            }
            if !summary.isEmpty { Text(summary).font(.caption2).foregroundStyle(Palette.faint) }
        }
    }

    private enum LoadStatus { case loading, ready, failed }
    private struct Content: Equatable {
        let html: String
        let dark: Bool
    }

    /// Don't flash a spinner for a warm, fast page. On a cold start the
    /// summary and loading state stay visible without obstructing the page.
    private struct LoadingHint: View {
        @State private var visible = false

        var body: some View {
            ZStack {
                if visible {
                    ProgressView().controlSize(.small).accessibilityLabel("加载中…")
                }
            }
            .task {
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { visible = true }
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    // Read the real delegate at the test gate. No page script, URL or content.
    @MainActor static func testNavigationStages(_ webView: WKWebView) -> String {
        (webView.navigationDelegate as? Sandbox.Coordinator)?.stages ?? "detached"
    }
    #endif

    /// deep-view's frame policy: inline scripts and styles only, pictures from data.
    private static let policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; form-action 'none'; base-uri 'none'"

    /// The page the block loads: the policy and the theme come before the markup, so nothing
    /// in the markup runs ahead of them. The colours are the ones `show_view` teaches (`--view-*`).
    private static func document(_ html: String, dark: Bool) -> String {
        let vars: [(String, String)] = dark
            ? [("ink", "#f2f2f3"), ("ink-2", "#a0a0a8"), ("ink-3", "#6f6f78"), ("line", "#34343a"), ("line-2", "#2a2a2f"), ("card", "#1c1c1f"), ("main", "#141416"), ("hover", "#26262b"), ("accent", "#f2f2f3"), ("accent-ink", "#141416"), ("green", "#34c38f"), ("star", "#f5b545"), ("danger", "#ff5c6c")]
            : [("ink", "#141416"), ("ink-2", "#5c5c66"), ("ink-3", "#9a9aa3"), ("line", "#e3e3e8"), ("line-2", "#efeff2"), ("card", "#f5f5f7"), ("main", "#ffffff"), ("hover", "#ececf0"), ("accent", "#141416"), ("accent-ink", "#ffffff"), ("green", "#10b981"), ("star", "#e8a317"), ("danger", "#e5484d")]
        let root = vars.map { "--view-\($0.0):\($0.1);--bt-\($0.0):\($0.1)" }.joined(separator: ";")
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(policy)">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
        <style>:root{\(root);color-scheme:\(dark ? "dark" : "light")}html,body{margin:0;padding:0;background:transparent;color:var(--view-ink);font:15px -apple-system,system-ui,sans-serif;overflow-wrap:anywhere}</style>
        <script>(()=>{const send=()=>window.webkit.messageHandlers.height.postMessage(Math.ceil(document.documentElement.getBoundingClientRect().height));new ResizeObserver(send).observe(document.documentElement);addEventListener('load',send)})()</script>
        </head><body>\(html)</body></html>
        """
    }

    private struct Sandbox: UIViewRepresentable {
        let content: Content
        @Binding var height: CGFloat
        @Binding var status: LoadStatus
        let active: Bool
        let witness: FishCardWitness?

        func makeCoordinator() -> Coordinator { Coordinator(height: $height, status: $status) }

        func makeUIView(context: Context) -> WKWebView {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.userContentController.add(context.coordinator, name: "height")
            let view = WKWebView(frame: .zero, configuration: configuration)
            view.navigationDelegate = context.coordinator
            view.isOpaque = false
            view.backgroundColor = .clear
            view.scrollView.backgroundColor = .clear
            view.scrollView.bounces = false
            // Start on creation, while SwiftUI is still laying out the card.
            // This is already a published view, never a partial tool call.
            context.coordinator.show(content, in: view, witness: witness)
            return view
        }

        func updateUIView(_ view: WKWebView, context: Context) {
            let coordinator = context.coordinator
            if coordinator.loaded != content {
                coordinator.show(content, in: view, witness: witness)
            } else if active {
                coordinator.recoverIfNeeded(view)
            }
        }

        static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
            coordinator.witness = nil
            coordinator.navigation = nil
            coordinator.loaded = nil
            view.navigationDelegate = nil
            view.stopLoading()
            view.configuration.userContentController.removeScriptMessageHandler(forName: "height")
        }

        @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
            var loaded: Content?
            var witness: FishCardWitness?
            var navigation: WKNavigation?
            private let height: Binding<CGFloat>
            private let status: Binding<LoadStatus>
            private var retried = false
            private var needsReload = false
            private var generation = 0
            #if DEBUG && targetEnvironment(simulator)
            private let origin = ContinuousClock.now
            private(set) var stages = ""
            private func trace(_ event: String) {
                guard stages.count < 480 else { return }
                stages += " \(event)@\(origin.duration(to: ContinuousClock.now))"
            }
            #endif

            init(height: Binding<CGFloat>, status: Binding<LoadStatus>) {
                self.height = height
                self.status = status
            }

            func show(_ content: Content, in view: WKWebView, witness: FishCardWitness?) {
                loaded = content
                self.witness = witness
                retried = false
                needsReload = false
                begin(content, in: view)
            }

            // Height messages and SwiftUI updates must not rebuild a large
            // HTML string or cause a second navigation for the same content.
            private func begin(_ content: Content, in view: WKWebView) {
                generation &+= 1
                #if DEBUG && targetEnvironment(simulator)
                trace("load")
                #endif
                let page = BotHTMLBlock.document(content.html, dark: content.dark)
                navigation = view.loadHTMLString(page, baseURL: nil)
                if navigation == nil {
                    let token = generation
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.loaded != nil else { return }
                        self.witness = nil
                        self.status.wrappedValue = .failed
                    }
                }
            }

            func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
                guard let navigation, navigation === self.navigation else { return }
                #if DEBUG && targetEnvironment(simulator)
                trace("start")
                #endif
                if status.wrappedValue != .loading { status.wrappedValue = .loading }
            }

            #if DEBUG && targetEnvironment(simulator)
            func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
                guard let navigation, navigation === self.navigation else { return }
                trace("commit")
            }
            #endif

            // Only retry our offline HTML. Don't reload an external tab or
            // report a recovery navigation as the original load's timing.
            func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
                guard loaded != nil else { return }
                #if DEBUG && targetEnvironment(simulator)
                trace("terminated")
                #endif
                generation &+= 1
                navigation = nil
                witness = nil
                guard !retried else { status.wrappedValue = .failed; return }
                needsReload = true
                status.wrappedValue = .loading
                if webView.window?.windowScene?.activationState == .foregroundActive {
                    recoverIfNeeded(webView)
                }
            }

            func recoverIfNeeded(_ webView: WKWebView) {
                guard needsReload, !retried, let loaded else { return }
                needsReload = false
                retried = true
                begin(loaded, in: webView)
            }

            func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
                guard let navigation, navigation === self.navigation else { return }
                self.navigation = nil
                witness = nil
                #if DEBUG && targetEnvironment(simulator)
                trace("failure-\((error as NSError).code)")
                #endif
                status.wrappedValue = .failed
            }

            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
                self.webView(webView, didFail: navigation, withError: error)
            }

            // Trust the main-frame navigation we started, never messages from the page.
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                guard let navigation, navigation === self.navigation else { return }
                #if DEBUG && targetEnvironment(simulator)
                trace("finish")
                #endif
                let report = witness
                witness = nil
                self.navigation = nil
                status.wrappedValue = .ready
                report?(.webLoaded)
            }

            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
                guard loaded != nil, message.frameInfo.isMainFrame, let value = message.body as? Double, value.isFinite else { return }
                let next = CGFloat(max(24, min(value, 4000)))
                if abs(next - height.wrappedValue) > 0.5 { height.wrappedValue = next }
            }

            /// Only the page itself loads; a link or a script that tries to go elsewhere is stopped.
            func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
                let local = action.navigationType == .other && action.request.url?.absoluteString == "about:blank"
                #if DEBUG && targetEnvironment(simulator)
                trace(local ? "local" : "blocked")
                #endif
                decisionHandler(local ? .allow : .cancel)
            }
        }
    }
}
