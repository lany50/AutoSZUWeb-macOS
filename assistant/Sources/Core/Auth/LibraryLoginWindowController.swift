import AppKit
import SwiftUI
import WebKit

public struct CapturedLibrarySession: Equatable, Sendable {
    public let token: String
    public let accNo: Int?
    public let displayName: String?
    public let usedOffCampusProxy: Bool

    public init(token: String, accNo: Int?, displayName: String?, usedOffCampusProxy: Bool) {
        self.token = token
        self.accNo = accNo
        self.displayName = displayName
        self.usedOffCampusProxy = usedOffCampusProxy
    }
}

/// Presents the official SZU Library IC login page (campus direct or off-campus EZProxy)
/// inside a local `WKWebView` so the user authenticates directly with the official portal.
/// Once logged in, captures the session token from `sessionStorage.userInfo` locally
/// and hands it to `AuthenticationManager` for Keychain storage.
@MainActor
public final class LibraryLoginWindowController {
    public static let shared = LibraryLoginWindowController()

    private var windowController: NSWindowController?

    private init() {}

    public func presentLogin(
        useOffCampusProxy: Bool,
        onCaptured: @escaping @MainActor (CapturedLibrarySession) -> Void
    ) {
        let initialURLString = useOffCampusProxy
            ? "http://p81-172.31.3.96.ezproxy.lib.szu.edu.cn/#/ic"
            : "http://172.31.3.96:81/#/ic"
        let initialURL = URL(string: initialURLString)!

        let contentView = LibraryLoginWindowView(
            initialURL: initialURL,
            useOffCampusProxy: useOffCampusProxy,
            onCaptured: { [weak self] session in
                onCaptured(session)
                self?.closeWindow()
            },
            onCancel: { [weak self] in
                self?.closeWindow()
            }
        )

        let hostingController = NSHostingController(rootView: contentView)

        if let existing = windowController?.window {
            existing.title = "登录深圳大学图书馆预约系统"
            existing.contentViewController = hostingController
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(contentViewController: hostingController)
        window.title = "登录深圳大学图书馆预约系统"
        window.setContentSize(NSSize(width: 960, height: 700))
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

private struct LibraryLoginWindowView: View {
    let initialURL: URL
    let useOffCampusProxy: Bool
    let onCaptured: (CapturedLibrarySession) -> Void
    let onCancel: () -> Void

    @State private var currentURL: URL
    @State private var isLoading = true
    @State private var statusMessage = "请在下方官方页面登录（账号密码仅输入官方页面，应用不会读取或上传密码）"
    @State private var loadError: String?
    @State private var manualCheckTrigger = UUID()
    @State private var reloadTrigger = UUID()

    init(
        initialURL: URL,
        useOffCampusProxy: Bool,
        onCaptured: @escaping (CapturedLibrarySession) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialURL = initialURL
        self.useOffCampusProxy = useOffCampusProxy
        self.onCaptured = onCaptured
        self.onCancel = onCancel
        _currentURL = State(initialValue: initialURL)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.blue)
                    Text(statusMessage)
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button("检测登录态") {
                        manualCheckTrigger = UUID()
                    }
                    .controlSize(.small)

                    Button("刷新") {
                        loadError = nil
                        reloadTrigger = UUID()
                    }
                    .controlSize(.small)

                    Button("关闭") {
                        onCancel()
                    }
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    Text(useOffCampusProxy ? "校外 EZProxy 模式" : "校内直连模式")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.14), in: Capsule())
                        .foregroundStyle(.blue)

                    Text(currentURL.absoluteString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer()

                    if isLoading {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .padding(10)
            .background(.bar)

            Divider()

            if let loadError {
                VStack(spacing: 12) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text("无法打开图书馆登录页")
                        .font(.headline)
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                    Button("重试") {
                        self.loadError = nil
                        reloadTrigger = UUID()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                LibraryLoginWebViewRepresentable(
                    initialURL: initialURL,
                    reloadTrigger: reloadTrigger,
                    manualCheckTrigger: manualCheckTrigger,
                    currentURL: $currentURL,
                    isLoading: $isLoading,
                    statusMessage: $statusMessage,
                    loadError: $loadError,
                    onCaptured: onCaptured
                )
            }
        }
    }
}

private struct LibraryLoginWebViewRepresentable: NSViewRepresentable {
    let initialURL: URL
    let reloadTrigger: UUID
    let manualCheckTrigger: UUID
    @Binding var currentURL: URL
    @Binding var isLoading: Bool
    @Binding var statusMessage: String
    @Binding var loadError: String?
    let onCaptured: (CapturedLibrarySession) -> Void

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
                await context.coordinator.inspectSession(showNotReadyFeedback: true)
            }
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: LibraryLoginWebViewRepresentable
        weak var webView: WKWebView?
        var lastReloadTrigger: UUID?
        var lastManualCheckTrigger: UUID?
        private var pollTask: Task<Void, Never>?
        private var hasCaptured = false

        init(parent: LibraryLoginWebViewRepresentable) {
            self.parent = parent
        }

        func startPolling() {
            stopPolling()
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1200))
                    guard !Task.isCancelled, let self, !self.hasCaptured else { break }
                    await self.inspectSession(showNotReadyFeedback: false)
                }
            }
        }

        func stopPolling() {
            pollTask?.cancel()
            pollTask = nil
        }

        func inspectSession(showNotReadyFeedback: Bool) async {
            guard let webView, !hasCaptured else { return }
            let proxy = CampusWebPage.library(proxy: true).allows(parent.initialURL)
            let page = CampusWebPage.library(proxy: proxy)
            guard page.allows(webView.url) else {
                if showNotReadyFeedback {
                    parent.statusMessage = "请先完成统一身份认证，等待页面跳回图书馆预约系统后再检测"
                }
                return
            }

            let js = """
            (() => {
              try {
                const raw = window.sessionStorage.getItem('userInfo');
                if (!raw) return null;
                const obj = JSON.parse(raw);
                if (!obj || !obj.token) return null;
                return {
                  token: String(obj.token),
                  accNo: obj.accNo ? Number(obj.accNo) : 0,
                  trueName: obj.trueName ? String(obj.trueName) : '',
                  logonName: obj.logonName ? String(obj.logonName) : ''
                };
              } catch (e) {
                return null;
              }
            })();
            """

            do {
                let result = try await page.evaluate("return " + js, in: webView)
                if let dict = result as? [String: Any],
                   let token = dict["token"] as? String,
                   !token.isEmpty {
                    hasCaptured = true
                    stopPolling()
                    let trueName = (dict["trueName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let logonName = (dict["logonName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayHint: String? = {
                        if let trueName, !trueName.isEmpty { return trueName }
                        if let logonName, !logonName.isEmpty { return Self.maskAccount(logonName) }
                        return nil
                    }()
                    let accNoNum = (dict["accNo"] as? NSNumber)?.intValue
                    let accNo = (accNoNum ?? 0) > 0 ? accNoNum : nil
                    parent.statusMessage = "登录成功，正在同步..."
                    parent.onCaptured(
                        CapturedLibrarySession(
                            token: token,
                            accNo: accNo,
                            displayName: displayHint,
                            usedOffCampusProxy: proxy
                        )
                    )
                } else if showNotReadyFeedback {
                    parent.statusMessage = "尚未检测到图书馆登录态，请在页面点击登录并完成后再试"
                }
            } catch {
                if showNotReadyFeedback {
                    parent.statusMessage = "正在等待页面就绪，请稍候重试"
                }
            }
        }

        private static func maskAccount(_ raw: String) -> String {
            guard raw.count >= 5 else { return raw }
            return "\(raw.prefix(2))***\(raw.suffix(2))"
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
            parent.loadError = nil
            if let url = webView.url {
                parent.currentURL = url
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
            if let url = webView.url {
                parent.currentURL = url
            }
            Task { @MainActor [weak self] in
                await self?.inspectSession(showNotReadyFeedback: false)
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
