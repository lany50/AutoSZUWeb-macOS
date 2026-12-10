import AppKit
import SwiftUI
import WebKit

/// 二次验证（企业微信）登录窗口。
///
/// 实机核查结论：深圳大学 CAS 明确把自助的短信/扫码通道关掉了
/// （登录页注入 `is_dynamicLogin = "false"`，且 `is_qrLogin` 未定义，
/// `authserver/mfa/*`、`multifactor/*` 全部 404）。也就是说「短信验证码登录」在服务端
/// 并不存在，客户端无法凭空造出来。
///
/// 所以这个窗口做的是能做的事：
/// 1. 打开官方 CAS 页面（带正确的 service），需要二次验证时在这里完成企业微信确认；
/// 2. 登录时勾选「记住登录 / 信任此设备」，CAS 会把设备指纹写进
///    `MULTIFACTOR_BROWSER_FINGERPRINT`，应用完整保留这个 Cookie，二次验证就不会反复触发；
/// 3. 登录成功后把 CAS / eHall Cookie 同步回应用，后续静默刷新继续用，不再要求验证。
///
/// 如果将来学校重新开放 `dynamicLogin`，同一套「短信页签自动切换 + 自动填学号 +
/// 自动获取验证码」的辅助脚本会立刻生效，不需要改代码。
@MainActor
public final class SMSLoginWindowController {
    public static let shared = SMSLoginWindowController()

    private var windowController: NSWindowController?

    private init() {}

    public func present(
        account: String,
        onCompleted: @escaping (Bool) -> Void
    ) {
        close()

        let casURL = Self.dynamicLoginURL(service: EhallSessionProbe.sportsEntryURL)
        let view = SMSLoginView(
            initialURL: casURL,
            account: account,
            onFinished: { [weak self] success in
                self?.close()
                onCompleted(success)
            },
            onCancel: { [weak self] in
                self?.close()
                onCompleted(false)
            }
        )

        let hostingController = NSHostingController(rootView: view)

        if let existing = windowController?.window {
            existing.contentViewController = hostingController
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(contentViewController: hostingController)
        window.title = "二次验证登录（统一身份认证）"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 900, height: 720))
        window.minSize = NSSize(width: 620, height: 520)
        window.center()
        window.isReleasedWhenClosed = false

        let controller = NSWindowController(window: window)
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func close() {
        windowController?.close()
        windowController = nil
    }

    static func dynamicLoginURL(service: URL) -> URL {
        var components = URLComponents(string: "https://authserver.szu.edu.cn/authserver/login")!
        components.queryItems = [
            URLQueryItem(name: "type", value: "dynamicLogin"),
            URLQueryItem(name: "service", value: service.absoluteString),
        ]
        return components.url ?? URL(string: "https://authserver.szu.edu.cn/authserver/login")!
    }
}

private struct SMSLoginView: View {
    let initialURL: URL
    let account: String
    let onFinished: (Bool) -> Void
    let onCancel: () -> Void

    @State private var isLoading = true
    @State private var status = "请在学校页面按提示完成二次验证"
    @State private var reloadTrigger = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "iphone.radiowaves.left.and.right")
                    .foregroundStyle(.blue)
                Text(status)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if isLoading { ProgressView().controlSize(.small) }
                Button("刷新") { reloadTrigger = UUID() }
                    .controlSize(.small)
                Button("关闭") { onCancel() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.bar)

            Divider()

            HStack(spacing: 6) {
                Text("学号 \(account)")
                    .font(.caption.weight(.medium))
                Text("· 可用的验证方式由学校决定")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            SMSWebView(
                initialURL: initialURL,
                account: account,
                reloadTrigger: reloadTrigger,
                isLoading: $isLoading,
                status: $status,
                onAuthenticated: { onFinished(true) }
            )
        }
    }
}

private struct SMSWebView: NSViewRepresentable {
    let initialURL: URL
    let account: String
    let reloadTrigger: UUID
    @Binding var isLoading: Bool
    @Binding var status: String
    let onAuthenticated: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(account: account)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        context.coordinator.parent = self
        context.coordinator.lastReload = reloadTrigger
        webView.load(URLRequest(url: initialURL))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReload != reloadTrigger {
            context.coordinator.lastReload = reloadTrigger
            webView.load(URLRequest(url: initialURL))
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: SMSWebView?
        weak var webView: WKWebView?
        var lastReload: UUID?
        private let account: String
        private var finished = false

        init(account: String) {
            self.account = account
        }

        /// 自动填学号、自动请求短信、自动提交——仅减少点击，不碰验证码本身。
        private static let assistance = """
            (function () {
              if (window.__szuSmsInstalled) { return; }
              window.__szuSmsInstalled = true;
              const ACC = account;
              let switched = false, codeRequested = false, submitted = false;

              const setNative = (el, val) => {
                const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value').set;
                setter.call(el, val);
                el.dispatchEvent(new Event('input', { bubbles: true }));
                el.dispatchEvent(new Event('change', { bubbles: true }));
              };

              const tick = () => {
                if (!(\(CampusWebPage.casLogin.documentCheck))) return;
                // 1) 切到「短信验证码」页签
                if (!switched) {
                  const span = document.getElementById('phoneLoginSpan');
                  if (span && span.getBoundingClientRect().width > 0) { try { span.click(); } catch (e) {} }
                  const tab = document.getElementById('phoneLogin_a');
                  if (tab) { try { tab.click(); } catch (e) {} }
                  switched = true;
                }

                // 2) 填学号（短信页签的输入框）
                const scope = document.querySelector('.m-phone') || document;
                const acc = scope.querySelector('#username') || document.getElementById('username');
                if (acc && acc.getBoundingClientRect().width > 0 && !acc.value) setNative(acc, ACC);

                const cap = scope.querySelector('#captcha');
                const dyn = scope.querySelector('#dynamicCode');

                // 3) 图形验证码填写后自动获取短信
                if (cap && cap.value && cap.value.length >= 4 && !codeRequested) {
                  const btn = scope.querySelector('a.get-code') || document.querySelector('a.get-code');
                  if (btn) { codeRequested = true; try { btn.click(); } catch (e) {} }
                }

                // 4) 短信验证码填写后自动登录
                if (dyn && dyn.value && dyn.value.length >= 4 && !submitted) {
                  submitted = true;
                  const submit = document.getElementById('login_submit');
                  if (submit) { try { submit.click(); } catch (e) {} }
                }
              };
              setInterval(tick, 600);
              setTimeout(tick, 500);
            })();
            """
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent?.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent?.isLoading = false
            if CampusWebPage.sports.allows(webView.url) {
                // Preview mode keeps the window open so the layout can be reviewed.
                if ProcessInfo.processInfo.environment["SZU_PANEL_PREVIEW"] == "sms" {
                    parent?.status = "（预览）已用现有票据直接登录成功"
                    return
                }
                guard !finished else { return }
                finished = true
                Task { @MainActor [weak self] in
                    await CookieBridge.importWebKitCookiesToSharedStorage()
                    self?.parent?.status = "登录成功，正在同步会话…"
                    self?.parent?.onAuthenticated()
                }
            } else if CampusWebPage.casLogin.allows(webView.url) {
                Task { @MainActor [weak webView, account] in
                    guard let webView else { return }
                    _ = try? await CampusWebPage.casLogin.evaluate(Self.assistance, in: webView,
                                                                   arguments: ["account": account])
                }
                let current = webView.url?.absoluteString ?? ""
                if current.contains("dynamicLogin") || current.contains("phoneLogin") {
                    parent?.status = "请按学校页面提示完成验证；如提供短信登录，可在此输入验证码"
                }
            }
        }

    }
}
