import AppKit
import SwiftUI
import WebKit

/// One-click payment for a venue order.
///
/// The official flow is: `payBookingInfo.do` returns two **server-signed** forms that post to
/// `https://olepay.szu.edu.cn/Order/CreateOrder`. That page then asks for
/// 账号（学号/卡号）+ 查询密码（默认身份证后六位）+ **图形验证码**.
///
/// The user reviews and submits payment on the gateway. Confirmation comes from the
/// exact venue order, including when the user closes the window before verification.
@MainActor
public final class PaymentWindowController {
    public static let shared = PaymentWindowController()

    private var shownOrderID: String?
    private var window: NSWindow?
    private var statusModel: PaymentStatusModel?

    private init() {}

    func focusIfOpen(orderID: String) -> Bool {
        guard let window, shownOrderID == orderID else { return false }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    public func present(
        order: SportsUnpaidOrder,
        quote: SportsPaymentQuote,
        channel: SportsPaymentChannel,
        account: String,
        password: String,
        onFinished: @escaping (SportsPaymentState) -> Void
    ) {
        guard !AppRuntime.isIsolated, order.isUnpaid, quote.channels.contains(channel),
              let request = SportsPaymentService.gatewayRequest(for: channel) else {
            onFinished(.unknown)
            return
        }
        if focusIfOpen(orderID: order.id) { return }
        close()
        shownOrderID = order.id

        let model = PaymentStatusModel()
        statusModel = model

        let view = PaymentWindowView(
            order: order,
            quote: quote,
            channel: channel,
            account: account,
            password: password,
            request: request,
            model: model,
            onClose: { [weak self] in
                self?.close()
            }
        )

        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = "支付 · \(order.summary)"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 860, height: 660))
        window.minSize = NSSize(width: 620, height: 480)
        window.center()
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("SZU.PaymentWindow")
        window.delegate = PaymentWindowDelegate.shared
        self.window = window
        PaymentWindowDelegate.shared.onClose = { [weak self] in
            self?.shownOrderID = nil
            self?.window = nil
            model.stopPolling()
            self?.statusModel = nil
            onFinished(model.state)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Verify against the real order state; the gateway CAPTCHA stays human-solved.
        model.startPolling(orderID: order.id)
    }

    public func close() {
        statusModel?.stopPolling()
        window?.close()
        window = nil
    }
}

@MainActor
private final class PaymentWindowDelegate: NSObject, NSWindowDelegate {
    static let shared = PaymentWindowDelegate()
    var onClose: (() -> Void)?

    func windowWillClose(_ notification: Notification) {
        let handler = onClose
        onClose = nil
        handler?()
    }
}

@MainActor
@Observable
final class PaymentStatusModel {
    var state: SportsPaymentState = .unknown
    var isPaid: Bool { state == .paid }
    var gatewayMessage: String?
    var attempts = 0
    var isChecking = false
    private var pollTask: Task<Void, Never>?

    func startPolling(orderID: String) {
        guard !AppRuntime.isIsolated else { return }
        stopPolling()
        isChecking = true
        pollTask = Task { [weak self] in
            for _ in 0..<24 {
                let result = await SportsPaymentService.shared.paymentState(orderID: orderID)
                guard !Task.isCancelled, let self else { return }
                self.attempts += 1
                self.state = result
                if result == .paid || result == .cancelled { break }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
            self?.isChecking = false
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        isChecking = false
    }
}

private struct PaymentWindowView: View {
    let order: SportsUnpaidOrder
    let quote: SportsPaymentQuote
    let channel: SportsPaymentChannel
    let account: String
    let password: String
    let request: URLRequest
    let model: PaymentStatusModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            PaymentWebView(
                request: request,
                account: account,
                password: password,
                status: model
            )
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: model.isPaid ? "checkmark.seal.fill" : "creditcard.fill")
                    .foregroundStyle(model.isPaid ? Color(nsColor: .systemGreen) : Color.accentColor)
                Text(model.isPaid ? "支付成功" : "订单支付")
                    .font(.headline)
                Spacer()
                Text("应付 ¥\(quote.totalText) · \(channel.kind.displayName)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("核对订单状态") { model.startPolling(orderID: order.id) }
                    .controlSize(.small).disabled(model.state == .paid || model.state == .cancelled)
                Button("关闭", action: onClose)
                    .controlSize(.small)
            }

            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(model.isPaid
                     ? "应用已确认该订单支付完成。"
                     : model.gatewayMessage ?? "核对金额和渠道后，请在学校页面点「下一步」，输入验证码，再确认付款。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Text(order.summary)
                    .font(.caption.weight(.medium))
                Text([order.dateText, order.timeRange].filter { !$0.isEmpty }.joined(separator: " "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if model.isPaid {
                    Label("已支付", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(nsColor: .systemGreen))
                } else if model.attempts > 0 {
                    Label(model.state.label, systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(.bar)
    }
}

struct PaymentWebView: NSViewRepresentable {
    let request: URLRequest
    let account: String
    let password: String
    let status: PaymentStatusModel

    func makeCoordinator() -> Coordinator {
        Coordinator(account: account, password: password, status: status)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        let coordinator = context.coordinator
        webView.navigationDelegate = coordinator
        Task { @MainActor [weak webView, weak coordinator] in
            do {
                let rules = try await WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: "SZUPaymentGateway-v1", encodedContentRuleList: PaymentGatewayPage.networkRules
                )
                guard let webView, let coordinator, !coordinator.closed, let rules else { return }
                webView.configuration.userContentController.add(rules)
                webView.load(request)
            } catch {
                coordinator?.status.gatewayMessage = "无法开启支付页保护。请关闭窗口，通过学校官网查看订单。"
            }
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.closed = true
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let account: String
        let password: String
        let status: PaymentStatusModel
        var closed = false

        init(account: String, password: String, status: PaymentStatusModel) {
            self.account = account
            self.password = password
            self.status = status
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.targetFrame != nil, SportsPaymentService.gateway.allows(action.request.url),
                  !action.shouldPerformDownload else {
                if action.targetFrame?.isMainFrame != false { status.gatewayMessage = PaymentGatewayPage.blockedMessage }
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard SportsPaymentService.gateway.allows(response.response.url), response.canShowMIMEType else {
                if response.isForMainFrame { status.gatewayMessage = PaymentGatewayPage.blockedMessage }
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !closed, PaymentGatewayPage.credentialPage.allows(webView.url), !account.isEmpty || !password.isEmpty else { return }
            let values = ["account": account, "password": password]
            Task { @MainActor [weak webView, weak self] in
                guard let webView, let self, !self.closed else { return }
                _ = try? await PaymentGatewayPage.credentialPage.evaluate(PaymentGatewayPage.fillFields,
                    in: webView, arguments: values)
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let error = error as NSError
            guard error.code != NSURLErrorCancelled, status.gatewayMessage == nil else { return }
            status.gatewayMessage = "学校支付页未能打开。请关闭窗口，在「我的预约」核对状态后再试。"
        }
    }
}

enum PaymentGatewayPage {
    // Only the reviewed order page is eligible for autofill. Other official pages remain usable manually.
    static let credentialPage = CampusWebPage("https://olepay.szu.edu.cn", paths: ["/Order/CreateOrder"])
    static let blockedMessage = "已阻止离开学校支付页。请在「我的预约」核对这笔订单，或前往学校官网。"

    // WebKit enforces this for scripts, forms, media and other network loads, including redirects.
    static let networkRules = #"""
    [
      {"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https://olepay[.]szu[.]edu[.]cn/"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^https://olepay[.]szu[.]edu[.]cn:443/"},"action":{"type":"ignore-previous-rules"}}
    ]
    """#

    // Runs in WebKit's isolated content world. Never submits a form, clicks a control, or changes a filled field.
    static let fillFields = """
    if (window.__szuPaymentFill) return;
    window.__szuPaymentFill = true;
    const origin = 'https://olepay.szu.edu.cn';
    const official = (value) => {
      try { const u = new URL(value, document.baseURI); return u.origin === origin && !u.username && !u.password; }
      catch { return false; }
    };
    const visible = el => el instanceof HTMLInputElement && !el.disabled && !el.readOnly &&
      el.getClientRects().length > 0 && getComputedStyle(el).visibility === 'visible';
    let observer;
    function fill() {
      if (!official(location.href) || location.pathname !== '/Order/CreateOrder' || window !== window.top) return false;
      const acc = document.getElementById('txtaccount'), pwd = document.getElementById('txt_pwd');
      const cap = document.getElementById('txtvalidate');
      if (!visible(acc) || !['text','tel','number'].includes(acc.type) || !visible(pwd) ||
          pwd.type !== 'password' || !visible(cap)) return false;
      const form = pwd.form;
      if (acc.form !== form || cap.form !== form) return false;
      if (form && (!official(form.action) || Array.from(form.elements).some(
          c => c.hasAttribute('formaction') && !official(c.formAction)))) return false;
      // The school can also show these fields in a same-page dialog without a form.
      // If the user changed the account, never supply a password saved for another person.
      if (acc.value && acc.value !== account) return false;
      if (!acc.value && account) acc.value = account;
      if (!pwd.value && password && account && acc.value === account) pwd.value = password;
      return true;
    }
    if (!fill()) {
      observer = new MutationObserver(() => { if (fill()) observer.disconnect(); });
      observer.observe(document.documentElement, {subtree:true, childList:true, attributes:true});
      window.addEventListener('pagehide', () => observer.disconnect(), {once:true});
    }
    """
}
