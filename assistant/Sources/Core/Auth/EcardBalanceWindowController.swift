import AppKit
import SwiftUI
import WebKit

/// Opens the official SZU campus-card portal (`https://ecard.szu.edu.cn/homeLogin.action`) in a
/// local `WKWebView` so the user signs in themselves (the portal requires a 6-digit card PIN plus
/// an image CAPTCHA, which is never bypassed or OCR'd).
///
/// Once signed in, the balance is located with several independent strategies because the portal
/// is a legacy `.action` application whose funding page markup is not stable:
/// 1. label-adjacent values (`体育经费` → next/previous text node)
/// 2. input/table cells near a funding label
/// 3. regex over the composed page text of every same-origin frame
/// 4. automatic click on a menu entry whose name contains 经费
///
/// A manual entry field is always available as the final, honest fallback.
@MainActor
public final class EcardBalanceWindowController {
    public static let shared = EcardBalanceWindowController()

    private var windowController: NSWindowController?

    private init() {}

    public func presentBalanceCheck(onCapturedBalance: @escaping @MainActor (String) -> Void) {
        let contentView = EcardBalanceWindowView(
            onCaptured: { [weak self] balance in
                onCapturedBalance(balance)
                self?.close()
            },
            onManualSubmit: { [weak self] text in
                guard let normalised = SportsFundingSnapshot.normalizeAmount(text) else { return false }
                onCapturedBalance(normalised)
                self?.close()
                return true
            },
            onCancel: { [weak self] in self?.close() }
        )
        let hostingController = NSHostingController(rootView: contentView)

        if let existing = windowController?.window {
            existing.contentViewController = hostingController
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(contentViewController: hostingController)
        window.title = "查询体育经费（深大校园卡）"
        window.setContentSize(NSSize(width: 960, height: 720))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("SZU.Ecard.BalanceWindow")

        let controller = NSWindowController(window: window)
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func close() {
        windowController?.close()
        windowController = nil
    }
}

private struct EcardBalanceWindowView: View {
    let onCaptured: (String) -> Void
    let onManualSubmit: (String) -> Bool
    let onCancel: () -> Void

    @State private var isLoading = true
    @State private var statusMessage = "登录校园卡系统后会自动读取「体育经费」；读不到可直接手动填写"
    @State private var scanTrigger = UUID()
    @State private var reloadTrigger = UUID()
    @State private var manualInput = ""
    @State private var manualError: String?

    private static let ecardURL = URL(string: "https://ecard.szu.edu.cn/homeLogin.action")!

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "creditcard")
                    .foregroundStyle(.blue)
                Text(statusMessage)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer()

                if isLoading { ProgressView().controlSize(.small) }

                Button("读取余额") { scanTrigger = UUID() }
                    .controlSize(.small)
                Button("刷新") { reloadTrigger = UUID() }
                    .controlSize(.small)
                Button("关闭", action: onCancel)
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.bar)

            Divider()

            HStack(spacing: 8) {
                Text("手动填写")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("例如 120.00", text: $manualInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 130)
                    .controlSize(.small)
                Button("使用该数值") {
                    let trimmed = manualInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard SportsFundingSnapshot.normalizeAmount(trimmed) != nil else {
                        manualError = "请输入有效的金额"
                        return
                    }
                    manualError = nil
                    _ = onManualSubmit(trimmed)
                }
                .controlSize(.small)
                if let manualError {
                    Text(manualError)
                        .font(.caption)
                        .foregroundStyle(Color(nsColor: .systemRed))
                }
                Spacer()
                Text("校园卡门户需要「查询密码 + 图形验证码」，因此必须由本人完成登录")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            Divider()

            EcardWebViewRepresentable(
                initialURL: Self.ecardURL,
                reloadTrigger: reloadTrigger,
                scanTrigger: scanTrigger,
                isLoading: $isLoading,
                statusMessage: $statusMessage,
                onCaptured: onCaptured
            )
        }
    }
}

private struct EcardWebViewRepresentable: NSViewRepresentable {
    let initialURL: URL
    let reloadTrigger: UUID
    let scanTrigger: UUID
    @Binding var isLoading: Bool
    @Binding var statusMessage: String
    let onCaptured: (String) -> Void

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
        context.coordinator.lastScanTrigger = scanTrigger
        webView.load(URLRequest(url: initialURL))
        context.coordinator.startPolling()
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadTrigger != reloadTrigger {
            context.coordinator.lastReloadTrigger = reloadTrigger
            webView.load(URLRequest(url: initialURL))
        }
        if context.coordinator.lastScanTrigger != scanTrigger {
            context.coordinator.lastScanTrigger = scanTrigger
            Task { @MainActor in
                await context.coordinator.scanForSportsBalance(showFeedback: true, allowNavigation: true)
            }
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: EcardWebViewRepresentable
        weak var webView: WKWebView?
        var lastReloadTrigger: UUID?
        var lastScanTrigger: UUID?
        private var pollTask: Task<Void, Never>?
        private var hasCaptured = false
        private var didAttemptNavigation = false

        init(parent: EcardWebViewRepresentable) {
            self.parent = parent
        }

        func startPolling() {
            stopPolling()
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1400))
                    guard !Task.isCancelled, let self, !self.hasCaptured else { break }
                    await self.scanForSportsBalance(showFeedback: false, allowNavigation: true)
                }
            }
        }

        func stopPolling() {
            pollTask?.cancel()
            pollTask = nil
        }

        /// Runs every extraction strategy. Returns the normalised amount when found.
        func scanForSportsBalance(showFeedback: Bool, allowNavigation: Bool) async {
            guard let webView, !hasCaptured, CampusWebPage.ecard.allows(webView.url) else { return }

            if let amount = await extractAmount(from: webView) {
                hasCaptured = true
                stopPolling()
                parent.statusMessage = "已读取体育经费：¥\(amount)"
                parent.onCaptured(amount)
                return
            }

            if allowNavigation, !didAttemptNavigation {
                didAttemptNavigation = true
                if await openFundingPageIfPossible(in: webView) {
                    parent.statusMessage = "正在打开「经费」页面…"
                    return
                }
            }

            if showFeedback {
                parent.statusMessage = "没找到「体育经费」数字：请先登录，或在门户左侧点开「经费/余额」页面后再点「读取余额」"
            }
        }

        private func extractAmount(from webView: WKWebView) async -> String? {
            let script = Self.extractionScript
            guard let rawResults = try? await CampusWebPage.ecard.evaluate("return " + script, in: webView) as? [Any] else {
                return nil
            }
            for case let candidate as String in rawResults {
                if let normalised = SportsFundingSnapshot.normalizeAmount(candidate) {
                    return normalised
                }
            }
            return nil
        }

        /// Clicks the first menu / link whose label mentions 经费, 余额, or 钱包.
        private func openFundingPageIfPossible(in webView: WKWebView) async -> Bool {
            let script = """
            (() => {
              function search(doc) {
                try {
                  const nodes = Array.from(doc.querySelectorAll('a, li, span, div, input[type="button"], input[type="submit"]'));
                  for (const el of nodes) {
                    const label = (el.innerText || el.value || el.title || '').trim();
                    if (!label || label.length > 14) continue;
                    if (label.includes('体育经费') || label.includes('经费查询') || label.includes('经费余额')) {
                      el.click();
                      return label;
                    }
                    if (label.includes('经费') && !label.includes('经费申请')) {
                      el.click();
                      return label;
                    }
                  }
                  const frames = doc.querySelectorAll('iframe, frame');
                  for (const f of frames) {
                    if (f.contentDocument) {
                      const hit = search(f.contentDocument);
                      if (hit) return hit;
                    }
                  }
                } catch (e) {}
                return null;
              }
              return search(document);
            })();
            """
            guard let hit = try? await CampusWebPage.ecard.evaluate("return " + script, in: webView) as? String else { return false }
            return !hit.isEmpty
        }

        /// Multi-strategy extraction. Returns candidate strings most-specific first.
        private static let extractionScript = """
        (() => {
          const results = [];
          const LABELS = ['体育经费', '经费余额', '可用经费', '剩余经费', '场地经费', '体育场馆经费', '账户余额', '卡余额', '余额'];

          function textOf(node) {
            return (node && node.innerText ? node.innerText : (node ? node.textContent : '')) || '';
          }

          function pushNumber(str) {
            if (!str) return;
            const matches = String(str).match(/-?\\d+(?:\\.\\d{1,2})?/g);
            if (matches && matches.length) results.push(matches[0]);
          }

          function scanDocument(doc) {
            let full = '';
            try { full = doc.body ? (doc.body.innerText || '') : ''; } catch (e) { full = ''; }

            // 1) label-adjacent text in the same block
            for (const label of LABELS) {
              const idx = full.indexOf(label);
              if (idx < 0) continue;
              const slice = full.slice(idx, idx + 80).replace(label, ' ');
              pushNumber(slice);
            }

            // 2) table cells / inputs near a funding label
            try {
              const cells = Array.from(doc.querySelectorAll('td, th, dd, dt, span, font, b, label, div'));
              for (const cell of cells) {
                const label = textOf(cell).trim();
                if (!label || label.length > 20) continue;
                if (!LABELS.some(l => label.includes(l))) continue;
                const siblings = [];
                if (cell.nextElementSibling) siblings.push(cell.nextElementSibling);
                if (cell.parentElement) siblings.push(...Array.from(cell.parentElement.children));
                for (const sib of siblings) {
                  pushNumber(textOf(sib));
                }
              }
            } catch (e) {}

            // 3) inputs whose name/id/placeholder mention funding
            try {
              const inputs = Array.from(doc.querySelectorAll('input'));
              for (const input of inputs) {
                const marker = ((input.name || '') + (input.id || '') + (input.placeholder || '')).toLowerCase();
                if (marker.includes('jingfei') || marker.includes('jf') || marker.includes('yue') || marker.includes('balance')) {
                  pushNumber(input.value);
                }
              }
            } catch (e) {}

            // 4) recurse into same-origin frames
            try {
              const frames = doc.querySelectorAll('iframe, frame');
              for (const f of frames) {
                if (f.contentDocument) scanDocument(f.contentDocument);
              }
            } catch (e) {}
          }

          try { scanDocument(document); } catch (e) {}
          return results;
        })();
        """

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
            didAttemptNavigation = false
            Task { @MainActor [weak self] in
                await self?.scanForSportsBalance(showFeedback: false, allowNavigation: true)
            }
        }
    }
}
