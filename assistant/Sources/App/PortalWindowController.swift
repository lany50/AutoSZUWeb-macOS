import AppKit
import SwiftUI
import WebKit

/// Opens official reservation pages either in a built-in WKWebView window (preserving
/// the user's selected slot banner and shared local cookies) or in the default browser.
@MainActor
public final class PortalWindowController {
    public static let shared = PortalWindowController()

    private var windowController: NSWindowController?

    private init() {}

    public func open(target: ReservationPortalTarget, behavior: LinkOpenBehavior) {
        switch behavior {
        case .defaultBrowser:
            NSWorkspace.shared.open(target.url)
        case .builtInWebView:
            presentWebWindow(for: target)
        }
    }

    private func presentWebWindow(for target: ReservationPortalTarget) {
        let contentView = OfficialPortalWebWindowView(target: target) { url in
            NSWorkspace.shared.open(url)
        }
        let hostingController = NSHostingController(rootView: contentView)

        if let existingWindow = windowController?.window {
            existingWindow.title = target.systemTitle
            existingWindow.contentViewController = hostingController
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(contentViewController: hostingController)
        window.title = target.systemTitle
        window.setContentSize(NSSize(width: 1080, height: 740))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        window.isReleasedWhenClosed = false

        let controller = NSWindowController(window: window)
        self.windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct OfficialPortalWebWindowView: View {
    let target: ReservationPortalTarget
    let onOpenExternal: (URL) -> Void

    @State private var currentURL: URL
    @State private var isLoading: Bool = true
    @State private var loadError: String?
    @State private var reloadTrigger = UUID()

    init(target: ReservationPortalTarget, onOpenExternal: @escaping (URL) -> Void) {
        self.target = target
        self.onOpenExternal = onOpenExternal
        _currentURL = State(initialValue: target.url)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: "bookmark.circle.fill")
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已选预约参考（仅协助定位，不会自动提交预约）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(target.selectionSummary)
                            .font(.subheadline.weight(.semibold))
                            .textSelection(.enabled)
                    }
                    Spacer()
                    if target.isMockTarget {
                        Text("Phase 1 测试链接")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    Button {
                        reloadTrigger = UUID()
                    } label: {
                        Label("刷新页面", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)

                    Button {
                        onOpenExternal(currentURL)
                    } label: {
                        Label("用默认浏览器打开", systemImage: "safari")
                    }
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    Text(currentURL.absoluteString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    Spacer()

                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .padding(10)
            .background(.bar)

            Divider()

            if let loadError {
                VStack(spacing: 10) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text("页面未能加载")
                        .font(.headline)
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                    HStack(spacing: 12) {
                        Button("重试加载") {
                            self.loadError = nil
                            reloadTrigger = UUID()
                        }
                        Button("打开官方说明入口") {
                            onOpenExternal(target.fallbackOfficialURL)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                PortalWKWebViewRepresentable(
                    initialURL: target.url,
                    reloadTrigger: reloadTrigger,
                    currentURL: $currentURL,
                    isLoading: $isLoading,
                    loadError: $loadError
                )
            }
        }
    }
}

private struct PortalWKWebViewRepresentable: NSViewRepresentable {
    let initialURL: URL
    let reloadTrigger: UUID
    @Binding var currentURL: URL
    @Binding var isLoading: Bool
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.lastReloadTrigger = reloadTrigger
        webView.load(URLRequest(url: initialURL))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadTrigger != reloadTrigger {
            context.coordinator.lastReloadTrigger = reloadTrigger
            webView.load(URLRequest(url: initialURL))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: PortalWKWebViewRepresentable
        var lastReloadTrigger: UUID?

        init(parent: PortalWKWebViewRepresentable) {
            self.parent = parent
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
