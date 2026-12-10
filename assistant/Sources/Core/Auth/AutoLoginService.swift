import AppKit
import Foundation
import WebKit

public enum AutoLoginResult: Equatable, Sendable {
    case librarySucceeded(CapturedLibrarySession)
    case sportsSucceeded(SportsUserIdentity)
    case captchaRequired(String)
    /// Password is right, but the school wants 企业微信 / 短信 二次验证.
    case secondFactorRequired(String)
    case credentialError(String)
    case failed(String)
}

public protocol AutoLoginServicing: Sendable {
    @MainActor
    func autoLoginLibrary(credentials: StoredCampusCredentials, useOffCampusProxy: Bool) async -> AutoLoginResult

    @MainActor
    func autoLoginSports(credentials: StoredCampusCredentials) async -> AutoLoginResult
}

/// Hosts an offscreen `WKWebView` inside a real `NSWindow` so WebKit performs full layout,
/// CSS evaluation, Vue rendering, and JS timer execution. Only used as a *fallback* now that
/// both systems are signed in over plain HTTP.
@MainActor
private final class OffscreenWebHost {
    let window: NSWindow
    let webView: WKWebView

    init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let frame = NSRect(x: 0, y: 0, width: 1024, height: 768)
        let webView = WKWebView(frame: frame, configuration: config)

        // Keep a real, ordered-in window so WebKit does not throttle timers or paint work to
        // zero. It is parked off every screen and effectively transparent, never focusable.
        let window = NSWindow(
            contentRect: NSRect(x: -24000, y: -24000, width: 1024, height: 768),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0.01
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.contentView = webView
        window.orderFrontRegardless()

        self.window = window
        self.webView = webView
    }

    func tearDown() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }
}

/// Performs silent, single-flight re-login.
///
/// Primary path (fast, deterministic, no UI):
/// - Library → `POST /ic-web/login` with the portal's own RSA handshake
/// - Sports  → `POST /authserver/login` with the portal's own AES handshake, then read the
///             `qljfwapp` identity from the returned HTML
///
/// Fallback path (only if the HTTP handshake cannot complete): a hardened offscreen `WKWebView`
/// that reuses any cookies already established, so no form automation is normally required.
@MainActor
public final class AutoLoginService: AutoLoginServicing {
    private let libraryClient: LibraryAccountLoginClient
    private let casClient: CASLoginClient
    private let sportsSession: URLSession

    public init(
        libraryClient: LibraryAccountLoginClient = .shared,
        casClient: CASLoginClient = .shared,
        sportsSession: URLSession = .shared
    ) {
        self.libraryClient = libraryClient
        self.casClient = casClient
        self.sportsSession = sportsSession
    }

    // MARK: - Library

    public func autoLoginLibrary(
        credentials: StoredCampusCredentials,
        useOffCampusProxy: Bool
    ) async -> AutoLoginResult {
        let account = credentials.effectiveLibraryAccount
        guard !account.isEmpty, !credentials.password.isEmpty else {
            return .credentialError("请填写校园卡号与密码")
        }

        // ── Primary: official /ic-web/login handshake (tried on both campus and EZProxy) ──
        var preferredProxy = useOffCampusProxy
        var lastUnreachable = ""

        for attempt in 0..<2 {
            if attempt == 1 {
                // Second attempt always flips transport: campus ⇄ EZProxy.
                preferredProxy.toggle()
            }
            let outcome = await libraryClient.login(
                account: account,
                password: credentials.password,
                useOffCampusProxy: preferredProxy
            )
            switch outcome {
            case .succeeded(let session):
                await CookieBridge.publishSharedCookiesToWebKit()
                return .librarySucceeded(session)
            case .badCredentials(let message):
                return .credentialError(message)
            case .captchaRequired(let message):
                return .captchaRequired(message)
            case .unreachable(let message):
                lastUnreachable = message
            }
        }

        // ── Fallback: hardened WebView form automation ──────────────────────────────
        if let fallback = await webViewLibraryLogin(
            account: account,
            password: credentials.password,
            useOffCampusProxy: preferredProxy
        ) {
            return fallback
        }
        return .failed(lastUnreachable.isEmpty ? "图书馆登录失败" : lastUnreachable)
    }

    // MARK: - Sports

    public func autoLoginSports(credentials: StoredCampusCredentials) async -> AutoLoginResult {
        let casAccount = credentials.effectiveCASAccount
        guard !casAccount.isEmpty, !credentials.password.isEmpty else {
            return .credentialError("请填写学号与密码")
        }

        // Reuse an existing eHall session whenever it is still alive.
        if let existing = await EhallSessionProbe.resolveIdentity(session: sportsSession).identity {
            await CookieBridge.publishSharedCookiesToWebKit()
            return .sportsSucceeded(existing)
        }

        // 「7 天免登录」：用本机已有的 CASTGC 票据换新会话，不需要密码。
        if await casClient.reuseTicketIfPossible(serviceURL: EhallSessionProbe.sportsEntryURL) {
            await CookieBridge.publishSharedCookiesToWebKit()
            if let identity = await EhallSessionProbe.resolveIdentity(session: sportsSession).identity {
                return .sportsSucceeded(identity)
            }
        }

        // ── Primary: official CAS handshake over HTTP ───────────────────────────────
        let casOutcome = await casClient.login(
            username: casAccount,
            password: credentials.password,
            serviceURL: EhallSessionProbe.sportsEntryURL
        )
        switch casOutcome {
        case .badCredentials(let message):
            return .credentialError(message)
        case .captchaRequired:
            return .captchaRequired("需要图形验证码，请点「二次验证」在官方页完成一次")
        case .secondFactorRequired:
            return .secondFactorRequired("统一身份认证要求企业微信二次验证，请点「二次验证」在官方页完成一次")
        case .failed(let message):
            // Network hiccups still allow the WebView fallback below.
            _ = message
        case .authenticated:
            break
        }

        await CookieBridge.publishSharedCookiesToWebKit()

        let probe = await EhallSessionProbe.resolveIdentity(session: sportsSession)
        if let identity = probe.identity {
            return .sportsSucceeded(identity)
        }

        // ── Fallback: load the official app in an offscreen WebView and read its globals ──
        if let identity = await webViewReadSportsIdentity() {
            return .sportsSucceeded(identity)
        }

        if probe.redirectedToLogin {
            return .captchaRequired("体育场馆需要手动登录一次（验证码/扫码），请点「登录」")
        }
        return .failed("未能读取体育场馆登录态")
    }

    // MARK: - WebView Fallback: Library

    private func webViewLibraryLogin(
        account: String,
        password: String,
        useOffCampusProxy: Bool
    ) async -> AutoLoginResult? {
        let targetURLString = useOffCampusProxy
            ? "http://p81-172.31.3.96.ezproxy.lib.szu.edu.cn/#/ic"
            : "http://172.31.3.96:81/#/ic"
        guard let url = URL(string: targetURLString) else { return nil }

        let host = OffscreenWebHost()
        defer { host.tearDown() }
        let webView = host.webView
        webView.load(URLRequest(url: url))

        var submitted = false
        var lastAttempt = Date.distantPast
        var lastStage = "加载图书馆页面"
        let deadline = Date().addingTimeInterval(16)

        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(500))
            let page = CampusWebPage.library(proxy: useOffCampusProxy)
            guard page.allows(webView.url) else { continue }

            if let session = await Self.readLibrarySession(in: webView, proxy: useOffCampusProxy) {
                await CookieBridge.importWebKitCookiesToSharedStorage()
                return .librarySucceeded(session)
            }

            if !submitted, Date().timeIntervalSince(lastAttempt) > 2.5 {
                lastAttempt = Date()
                lastStage = "填写图书馆登录"
                switch await Self.attemptLibraryFormSubmit(in: webView, page: page, username: account, password: password) {
                case .submitted:
                    submitted = true
                    lastStage = "等待图书馆响应"
                case .captchaRequired:
                    return .captchaRequired("图书馆需要验证码，请手动登录一次")
                case .notReady:
                    break
                }
            }
        }
        _ = lastStage
        return nil
    }

    // MARK: - WebView Fallback: Sports identity read

    private func webViewReadSportsIdentity() async -> SportsUserIdentity? {
        let host = OffscreenWebHost()
        defer { host.tearDown() }
        let webView = host.webView
        webView.load(URLRequest(url: EhallSessionProbe.sportsEntryURL))

        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(500))
            let script = """
            (() => {
              try {
                const uid = typeof USERID !== 'undefined' ? String(USERID || '') : '';
                const uname = (typeof USER_INFO !== 'undefined' && USER_INFO && USER_INFO.userName)
                  ? String(USER_INFO.userName) : '';
                if (!uid && !uname) return null;
                return { userId: uid, userName: uname };
              } catch (e) { return null; }
            })();
            """
            if let dict = try? await CampusWebPage.sports.evaluate("return " + script, in: webView, world: .page) as? [String: Any] {
                let uid = (dict["userId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let uname = (dict["userName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !uid.isEmpty || !uname.isEmpty {
                    await CookieBridge.importWebKitCookiesToSharedStorage()
                    return SportsUserIdentity(userId: uid, userName: uname)
                }
            }
        }
        return nil
    }

    // MARK: - Verified Official Page Helpers

    private enum FormSubmitAttempt {
        case submitted
        case captchaRequired
        case notReady
    }

    private static func attemptLibraryFormSubmit(in webView: WKWebView, page: CampusWebPage,
                                                 username: String, password: String) async -> FormSubmitAttempt {
        guard page.allows(webView.url) else { return .notReady }

        // Only the non-secret Vue action needs to run in the page's own world.
        let showDialog = """
          const pass = document.querySelector('input[type="password"]');
          if (!pass || getComputedStyle(pass).display === 'none') {
            const app = document.querySelector('#app');
            if (app && app.__vue__ && app.__vue__.$store)
              app.__vue__.$store.commit('setIsLoginShow', true);
          }
        """
        _ = try? await page.evaluate(showDialog, in: webView, world: .page)
        let js = """
          const passInput = document.querySelector('input[type="password"]');
          if (!passInput || getComputedStyle(passInput).display === 'none') return 'not_ready';

          const container = passInput.closest('.el-dialog, form, .login-box') || document;
          const textInputs = Array.from(container.querySelectorAll('input[type="text"], input:not([type])'))
            .filter(el => getComputedStyle(el).display !== 'none' && el.getBoundingClientRect().width > 0);
          if (textInputs.some(el => (el.placeholder || '').includes('验证码'))) return 'captcha';

          const userInput = textInputs[0];
          if (!userInput) return 'not_ready';

          const setNativeValue = (el, val) => {
            const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value').set;
            setter.call(el, val);
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          };

          setNativeValue(userInput, username);
          setNativeValue(passInput, password);

          const submitBtn = Array.from(container.querySelectorAll('button')).find(b =>
            b.getBoundingClientRect().width > 0 && b.innerText && (b.innerText.includes('登录') || b.innerText.includes('Login'))
          );
          if (!submitBtn) return 'not_ready';
          submitBtn.click();
          return 'submitted';
        """

        guard let res = try? await page.evaluate(js, in: webView, arguments: ["username": username, "password": password]) as? String else {
            return .notReady
        }
        switch res {
        case "captcha": return .captchaRequired
        case "submitted": return .submitted
        default: return .notReady
        }
    }

    private static func readLibrarySession(in webView: WKWebView, proxy: Bool) async -> CapturedLibrarySession? {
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
          } catch (e) { return null; }
        })();
        """
        guard let dict = try? await CampusWebPage.library(proxy: proxy).evaluate("return " + js, in: webView) as? [String: Any],
              let token = dict["token"] as? String,
              !token.isEmpty else {
            return nil
        }
        let trueName = (dict["trueName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let logonName = (dict["logonName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hint = (trueName?.isEmpty == false) ? trueName : logonName
        let accNoNum = (dict["accNo"] as? NSNumber)?.intValue
        return CapturedLibrarySession(
            token: token,
            accNo: (accNoNum ?? 0) > 0 ? accNoNum : nil,
            displayName: hint,
            usedOffCampusProxy: proxy
        )
    }

}
