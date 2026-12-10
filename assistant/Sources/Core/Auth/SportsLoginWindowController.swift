import AppKit
import SwiftUI
import WebKit

/// Presents the official SZU ehall Sports Venue login flow (`authserver.szu.edu.cn`, supporting
/// Enterprise WeChat QR scan and password) inside a local `WKWebView`.
/// Once redirected back to `ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/`, captures `USERID` and
/// `USER_INFO.userName` while keeping session cookies in `WKWebsiteDataStore.default()`.
@MainActor
public final class SportsLoginWindowController {
    public static let shared = SportsLoginWindowController()

    private var windowController: NSWindowController?

    private init() {}

    public func presentLogin(onCaptured: @escaping @MainActor (SportsUserIdentity) -> Void) {
        let contentView = SportsLoginWindowView(
            initialURL: SportsVenueSlot.officialEntryURL,
            onCaptured: { [weak self] identity in
                onCaptured(identity)
                self?.closeWindow()
            },
            onCancel: { [weak self] in
                self?.closeWindow()
            }
        )

        let hostingController = NSHostingController(rootView: contentView)

        if let existing = windowController?.window {
            existing.title = "登录深圳大学体育场馆"
            existing.contentViewController = hostingController
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(contentViewController: hostingController)
        window.title = "登录深圳大学体育场馆"
        window.setContentSize(NSSize(width: 980, height: 720))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        window.isReleasedWhenClosed = false

        let controller = NSWindowController(window: window)
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func closeWindow() {
        windowController?.close()
    }
}

private struct SportsLoginWindowView: View {
    let initialURL: URL
    let onCaptured: (SportsUserIdentity) -> Void
    let onCancel: () -> Void

    @State private var isLoading = true
    @State private var statusMessage = "请扫码或登录统一身份认证，完成后自动同步"
    @State private var loadError: String?
    @State private var manualCheckTrigger = UUID()
    @State private var reloadTrigger = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "figure.badminton")
                    .font(.title3)
                    .foregroundStyle(.teal)
                Text(statusMessage)
                    .font(.body.weight(.medium))
                Spacer()
                if isLoading {
                    ProgressView().controlSize(.small)
                }
                Button("检测登录") {
                    manualCheckTrigger = UUID()
                }
                .controlSize(.regular)
                Button("刷新") {
                    loadError = nil
                    reloadTrigger = UUID()
                }
                .controlSize(.regular)
                Button("关闭") {
                    onCancel()
                }
                .controlSize(.regular)
            }
            .padding(12)
            .background(.bar)

            Divider()

            if let loadError {
                VStack(spacing: 12) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text("无法打开体育场馆登录页")
                        .font(.headline)
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("重试") {
                        self.loadError = nil
                        reloadTrigger = UUID()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SportsLoginWebViewRepresentable(
                    initialURL: initialURL,
                    reloadTrigger: reloadTrigger,
                    manualCheckTrigger: manualCheckTrigger,
                    isLoading: $isLoading,
                    statusMessage: $statusMessage,
                    loadError: $loadError,
                    onCaptured: onCaptured
                )
            }
        }
    }
}

private struct SportsLoginWebViewRepresentable: NSViewRepresentable {
    let initialURL: URL
    let reloadTrigger: UUID
    let manualCheckTrigger: UUID
    @Binding var isLoading: Bool
    @Binding var statusMessage: String
    @Binding var loadError: String?
    let onCaptured: (SportsUserIdentity) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        context.coordinator.lastReloadTrigger = reloadTrigger
        context.coordinator.lastManualCheckTrigger = manualCheckTrigger
        webView.load(URLRequest(url: initialURL))
        context.coordinator.startPolling()
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadTrigger != reloadTrigger {
            context.coordinator.lastReloadTrigger = reloadTrigger
            webView.load(URLRequest(url: initialURL))
        }
        if context.coordinator.lastManualCheckTrigger != manualCheckTrigger {
            context.coordinator.lastManualCheckTrigger = manualCheckTrigger
            Task { @MainActor in
                await context.coordinator.inspectSession(showFeedback: true)
            }
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: SportsLoginWebViewRepresentable
        weak var webView: WKWebView?
        var lastReloadTrigger: UUID?
        var lastManualCheckTrigger: UUID?
        private var pollTask: Task<Void, Never>?
        private var hasCaptured = false

        init(parent: SportsLoginWebViewRepresentable) {
            self.parent = parent
        }

        func startPolling() {
            stopPolling()
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1200))
                    guard !Task.isCancelled, let self, !self.hasCaptured else { break }
                    await self.inspectSession(showFeedback: false)
                }
            }
        }

        func stopPolling() {
            pollTask?.cancel()
            pollTask = nil
        }

        func inspectSession(showFeedback: Bool) async {
            guard let webView, !hasCaptured else { return }
            guard CampusWebPage.sports.allows(webView.url) else {
                if showFeedback {
                    parent.statusMessage = "请先完成扫码或密码登录"
                }
                return
            }

            let js = """
            (() => {
              try {
                const uid = typeof USERID !== 'undefined' ? String(USERID || '') : '';
                const uname = (typeof USER_INFO !== 'undefined' && USER_INFO && USER_INFO.userName)
                  ? String(USER_INFO.userName) : '';
                if (!uid && !uname) return null;
                return { userId: uid, userName: uname };
              } catch (e) {
                return null;
              }
            })();
            """

            do {
                let result = try await CampusWebPage.sports.evaluate("return " + js, in: webView, world: .page)
                if let dict = result as? [String: Any] {
                    let uid = (dict["userId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let uname = (dict["userName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !uid.isEmpty || !uname.isEmpty {
                        hasCaptured = true
                        stopPolling()
                        parent.statusMessage = "登录成功，正在同步..."
                        parent.onCaptured(SportsUserIdentity(userId: uid, userName: uname))
                        return
                    }
                }
                if showFeedback {
                    parent.statusMessage = "页面加载中，请稍候再点检测"
                }
            } catch {
                if showFeedback {
                    parent.statusMessage = "等待页面就绪..."
                }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
            parent.loadError = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
            Task { @MainActor [weak self] in
                await self?.inspectSession(showFeedback: false)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        private func handleError(_ error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            parent.isLoading = false
            parent.loadError = error.localizedDescription
        }
    }
}
