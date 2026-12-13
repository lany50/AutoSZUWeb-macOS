import AppKit
import SwiftUI
import WebKit

enum ShuttleMapOrigin {
    static let home = URL(string: "https://kpeak.szu.edu.cn:8443/")!

    static func allows(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.host?.lowercased() == home.host,
              url.port == home.port, url.user == nil, url.password == nil else { return false }
        return true
    }
}

/// The school map has its own temporary browsing session. Only mounting the
/// selected map page in a visible workspace starts a navigation.
struct ShuttleMapView: View {
    @StateObject private var page = ShuttleMapPage()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button { page.back() } label: { Label("返回", systemImage: "chevron.backward") }
                    .disabled(!page.canGoBack)
                Button { page.reload() } label: {
                    Label(page.failure == nil ? "刷新" : "重试", systemImage: "arrow.clockwise")
                }
                .disabled(page.loading && page.failure == nil)
                Spacer(minLength: 4)
                Button {
                    if !AppRuntime.isIsolated { NSWorkspace.shared.open(ShuttleMapOrigin.home) }
                } label: {
                    Label("在浏览器打开", systemImage: "safari")
                }
            }
            .buttonStyle(.borderless)
            .lineLimit(1)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .disabled(AppRuntime.isIsolated)
            Divider()
            if AppRuntime.isIsolated {
                ContentUnavailableView("学校地图", systemImage: "map", description: Text("离线演示不连接荔园小巴网站。"))
            } else {
                ShuttleMapContainer(page: page)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        if let failure = page.failure {
                            ContentUnavailableView("未能打开学校地图", systemImage: "map", description: Text(failure))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.background)
                        } else if page.loading {
                            ProgressView("正在加载学校地图…")
                                .padding(18)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ShuttleMapContainer: NSViewRepresentable {
    let page: ShuttleMapPage

    func makeNSView(context: Context) -> Host { Host(page: page) }
    func updateNSView(_ nsView: Host, context: Context) {}
    static func dismantleNSView(_ nsView: Host, coordinator: ()) { nsView.detach() }

    /// The workspace retains its view hierarchy on close. Tear down WebKit
    /// there as well as when the user switches away from the map.
    final class Host: NSView {
        let page: ShuttleMapPage
        private weak var observedWindow: NSWindow?

        init(page: ShuttleMapPage) {
            self.page = page
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window, !AppRuntime.isIsolated else { return }
            observedWindow = window
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(opened(_:)), name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(closed(_:)), name: NSWindow.willCloseNotification, object: window)
            Task { @MainActor [weak self] in
                guard let self, self.observedWindow?.isVisible == true else { return }
                self.page.attach(to: self)
            }
        }

        @objc private func opened(_ notification: Notification) { page.attach(to: self) }
        @objc private func closed(_ notification: Notification) { page.stop(in: self) }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            observedWindow = nil
            page.stop(in: self)
        }
    }
}

@MainActor
final class ShuttleMapPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published private(set) var loading = true
    @Published private(set) var canGoBack = false
    @Published private(set) var failure: String?
    private(set) weak var webView: WKWebView?
    private var backObservation: NSKeyValueObservation?

    func attach(to host: NSView) {
        guard !AppRuntime.isIsolated, webView == nil, host.window != nil else { return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: host.bounds, configuration: configuration)
        view.autoresizingMask = [.width, .height]
        view.allowsBackForwardNavigationGestures = true
        view.allowsLinkPreview = false
        view.navigationDelegate = self
        view.uiDelegate = self
        host.addSubview(view)
        webView = view
        canGoBack = false
        backObservation = view.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.canGoBack = self?.webView?.canGoBack == true }
        }
        reload()
    }

    func stop(in host: NSView) {
        guard let view = webView, view.superview === host else { return }
        backObservation?.invalidate()
        backObservation = nil
        webView = nil
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
        view.removeFromSuperview()
    }

    func back() {
        guard !AppRuntime.isIsolated, let webView, webView.canGoBack else { return }
        failure = nil
        webView.goBack()
    }

    func reload() {
        guard !AppRuntime.isIsolated, let webView else { return }
        loading = true
        failure = nil
        webView.load(URLRequest(url: ShuttleMapOrigin.home, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard webView === self.webView, let target = action.targetFrame, !action.shouldPerformDownload else { return .cancel }
        guard target.isMainFrame else { return .allow }
        guard ShuttleMapOrigin.allows(action.request.url) else {
            fail("已阻止地图跳转到其他网站。请重试，或用浏览器打开学校地图。")
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard webView === self.webView else { return .cancel }
        guard response.isForMainFrame else { return .allow }
        guard ShuttleMapOrigin.allows(response.response.url),
              response.canShowMIMEType, let http = response.response as? HTTPURLResponse,
              (200..<400).contains(http.statusCode) else {
            fail("学校地图暂时不可用，请重试或在浏览器打开。")
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        loading = true
        failure = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        loading = false
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView, failure == nil else { return }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        fail("请检查网络连接后重试，或在浏览器打开荔园小巴。")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        fail("地图已停止响应，请重试。")
    }

    private func fail(_ text: String) {
        loading = false
        failure = text
    }

    @available(macOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision { .deny }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        completionHandler(nil)
    }
}
