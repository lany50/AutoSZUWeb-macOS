import AppKit
import SwiftUI
import WebKit

enum CommunityPortalDestination: Equatable {
    case list, history, venue(Int)
    var url: URL {
        let route: String
        switch self {
        case .list: route = "list"
        case .history: route = "history"
        case .venue(let id): route = id > 0 ? "rule?id=\(id)" : "list"
        }
        return URL(string: "http://swzx.szu.edu.cn/#/pages/booth/szu-booth-" + route)!
    }
    var title: String {
        switch self {
        case .list: "学校预约列表"
        case .history: "学校预约记录"
        case .venue: "所选场地"
        }
    }
}
enum CommunityPortalPolicy {
    static func permits(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              url.port == nil || (scheme == "https" && url.port == 443) || (scheme == "http" && url.port == 80)
        else { return false }
        return (host == "swzx.szu.edu.cn" && ["http", "https"].contains(scheme))
            || (host == "authserver.szu.edu.cn" && scheme == "https")
    }
}

@MainActor
enum CommunityPortal {
    private static var controller: NSWindowController?
    private static var active: CommunityPortalBrowser?
    private static var anonymousStore: WKWebsiteDataStore?

    static func open(_ destination: CommunityPortalDestination) { present(destination) }

    static func present(_ destination: CommunityPortalDestination, booking: CommunityBookingHandoff? = nil) {
        guard !AppRuntime.isIsolated, let session = SZUAppDelegate.session else { return }
        active?.stop()
        let manager = session.manager
        let defaults = session.defaults
        let owner = CommunityPortalLogin.owner(manager.authManager.readCredentials())
        if defaults.string(forKey: CommunityPortalLogin.ownerKey) != owner {
            invalidate(defaults: defaults)
        }
        let store: WKWebsiteDataStore
        if let owner {
            let id = defaults.string(forKey: CommunityPortalLogin.profileKey).flatMap(UUID.init(uuidString:)) ?? UUID()
            defaults.set(id.uuidString, forKey: CommunityPortalLogin.profileKey)
            defaults.set(owner, forKey: CommunityPortalLogin.ownerKey)
            store = WKWebsiteDataStore(forIdentifier: id)
        } else {
            store = anonymousStore ?? .nonPersistent()
            anonymousStore = store
        }
        let browser = CommunityPortalBrowser(destination: destination, store: store, session: session, booking: booking)
        active = browser
        let content = NSHostingController(rootView: CommunityPortalPage(destination: destination, browser: browser, booking: booking))
        let window: NSWindow
        if let existing = controller?.window {
            window = existing
            window.contentViewController = content
        } else {
            window = NSWindow(contentViewController: content)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(.init(width: 880, height: 680))
            window.minSize = .init(width: 600, height: 450)
            window.center()
            controller = NSWindowController(window: window)
        }
        window.title = "学生社区空间 · " + destination.title
        window.delegate = browser
        controller?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        browser.start()
    }

    /// Rotate on removal or replacement of saved credentials, even when an old page is open.
    static func invalidate(defaults: UserDefaults) {
        if active?.session.defaults === defaults {
            active?.stop()
            controller?.window?.delegate = nil
            controller?.close()
            controller?.window?.contentViewController = nil
            active = nil
            controller = nil
        }
        anonymousStore = nil
        if let id = defaults.string(forKey: CommunityPortalLogin.profileKey).flatMap(UUID.init(uuidString:)) {
            let store = WKWebsiteDataStore(forIdentifier: id)
            Task { @MainActor in
                await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
                try? await WKWebsiteDataStore.remove(forIdentifier: id)
            }
        }
        for key in [CommunityPortalLogin.historyEnabledKey, CommunityPortalLogin.profileKey, CommunityPortalLogin.ownerKey, CommunityPortalLogin.passwordAttemptedKey] {
            defaults.removeObject(forKey: key)
        }
        if let session = SZUAppDelegate.session, session.defaults === defaults {
            session.manager.forgetCommunityHistory()
        }
    }
}

@MainActor
private final class CommunityPortalBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    let webView: WKWebView
    let session: AssistantSession
    let destination: CommunityPortalDestination
    let booking: CommunityBookingHandoff?
    private var urlObserver: NSKeyValueObservation?
    private var currentWork: Task<Void, Never>?
    private var examined: URL?
    private var stopped = false
    private var activeSavedLogin = false
    private var loginStarted = false
    private var needsReturn = false
    private var skipSharedSSO = false
    private var revision = 0
    @Published var location = ""
    @Published var message: String?
    @Published var account: CommunityAccountState = .checking {
        didSet {
            #if DEBUG
            reportCheck()
            #endif
        }
    }
    #if DEBUG
    private var lastCheck: CommunityAccountState?
    private func reportCheck() {
        guard ProcessInfo.processInfo.environment["SZU_COMMUNITY_ACCOUNT_CHECK"] == "1",
              lastCheck != account, [.matched, .differentAccount, .needsVerification, .disabled, .unavailable, .manual, .guest].contains(account) else { return }
        lastCheck = account
        FileHandle.standardOutput.write(Data(("community-account-check: " + account.rawValue + "\n").utf8))
        if [.matched, .disabled, .unavailable, .manual, .guest, .differentAccount].contains(account) { NSApp.terminate(nil) }
    }
    #endif
    init(destination: CommunityPortalDestination, store: WKWebsiteDataStore, session: AssistantSession, booking: CommunityBookingHandoff?) {
        self.session = session
        self.destination = destination
        self.booking = booking
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        urlObserver = webView.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.pageReady() }
        }
    }
    func start() {
        // Identity is checked on the public list before loading a personal record or booking page.
        needsReturn = destination != .list
        visit(CommunityPortalDestination.list.url)
    }
    func stop() {
        stopped = true
        currentWork?.cancel()
        booking?.cancel()
        urlObserver?.invalidate()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }
    func windowWillClose(_ notification: Notification) { stop() }
    func visit(_ url: URL) {
        guard !stopped, CommunityPortalPolicy.permits(url) else { return }
        message = nil
        examined = nil
        webView.load(URLRequest(url: url))
    }
    func reconnect() {
        currentWork?.cancel()
        revision += 1
        let stamp = revision
        account = .checking
        currentWork = Task {
            // Discard the mismatched venue and CAS sessions from this profile only.
            let store = webView.configuration.websiteDataStore
            await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            guard !Task.isCancelled, !stopped, stamp == revision else { return }
            skipSharedSSO = true
            loginStarted = false
            needsReturn = true
            visit(CommunityPortalDestination.list.url)
        }
    }
    func beginLogin(automatic: Bool, useSavedOnce: Bool = false) async {
        guard !stopped else { return }
        activeSavedLogin = automatic || useSavedOnce
        loginStarted = true
        needsReturn = true
        account = .signingIn
        let manager = session.manager
        if automatic && !skipSharedSSO && manager.settings.autoLoginEnabled,
           let creds = manager.authManager.readCredentials(), let sports = manager.authManager.readSportsIdentity(),
           CommunityPortalLogin.expectedAccounts(creds).contains(sports.userId) {
            let target = webView.configuration.websiteDataStore.httpCookieStore
            // Reuse only a host-scoped CAS SSO ticket from this app's same school account.
            // WebKit sends it to the secure CAS host; it never goes on a venue request.
            let secureCAS = { (c: HTTPCookie) in
                c.name == "CASTGC" && c.isSecure && c.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == "authserver.szu.edu.cn"
                    && CookieBridge.matches(cookie: c, url: CommunityPortalLogin.casLogin)
            }
            let own = await target.allCookies()
            if !own.contains(where: secureCAS) {
                let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
                let shared = HTTPCookieStorage.shared.cookies(for: CommunityPortalLogin.casLogin) ?? []
                if let ticket = (cookies + shared).first(where: secureCAS), !stopped, !Task.isCancelled {
                    await target.setCookie(ticket)
                }
            }
        }
        guard !stopped, !Task.isCancelled else { return }
        visit(CommunityPortalLogin.loginURL(for: destination))
    }
    private func manualStep(_ reason: String, hint: String? = nil) {
        if let hint { message = hint }
        #if DEBUG
        if ProcessInfo.processInfo.environment["SZU_COMMUNITY_ACCOUNT_CHECK"] == "1" {
            // Only fixed local reason codes. Never include a URL, form text, account or cookie.
            FileHandle.standardOutput.write(Data(("community-login-step: " + reason + "\n").utf8))
        }
        #endif
        account = .needsVerification
    }
    func pageReady() {
        guard !stopped, !webView.isLoading, let url = webView.url, url != examined else { return }
        examined = url
        currentWork?.cancel()
        revision += 1
        let stamp = revision
        currentWork = Task {
            let manager = session.manager
            if CampusWebPage.cas.allows(url) {
                guard CommunityPortalLogin.allowsAutomaticCAS(url) else { manualStep("officialFollowUp"); return }
                guard activeSavedLogin else { manualStep("manualLogin"); return }
                guard manager.autoLoginHaltedReason == nil else { manualStep("credentialError"); return }
                guard !session.defaults.bool(forKey: CommunityPortalLogin.passwordAttemptedKey) else {
                    manualStep("previousAttempt", hint: "此前已尝试过自动登录。请在学校页面继续，或在助手设置里更新密码。")
                    return
                }
                guard let creds = manager.authManager.readCredentials() else { manualStep("noSavedAccount"); return }
                account = .signingIn
                var ready = await CommunityPortalLogin.readiness(in: webView, account: creds.effectiveCASAccount)
                for _ in 0..<8 where ready == .waiting {
                    try? await Task.sleep(for: .milliseconds(220))
                    guard !stopped, !Task.isCancelled, stamp == revision else { return }
                    ready = await CommunityPortalLogin.readiness(in: webView, account: creds.effectiveCASAccount)
                }
                guard !stopped, !Task.isCancelled, stamp == revision else { return }
                guard ready == .ready else { manualStep(ready.rawValue); return }
                session.defaults.set(true, forKey: CommunityPortalLogin.passwordAttemptedKey)
                let submitted = await CommunityPortalLogin.submit(in: webView, credentials: creds)
                if submitted == false { session.defaults.removeObject(forKey: CommunityPortalLogin.passwordAttemptedKey) }
                if submitted != false { try? await Task.sleep(for: .seconds(2.0)) }
                guard !stopped, !Task.isCancelled, stamp == revision, webView.url == url, !webView.isLoading else { return }
                manualStep(submitted == false ? "formChanged" : "schoolPrompt")
                return
            }
            guard CommunityPortalLogin.document(for: url) != nil else { return }
            let creds = manager.authManager.readCredentials()
            let state = await CommunityPortalLogin.current(in: webView, credentials: creds)
            guard !stopped, !Task.isCancelled, stamp == revision, webView.url == url else { return }
            if state == .guest, !loginStarted, manager.settings.autoLoginEnabled, creds != nil {
                await beginLogin(automatic: true)
                return
            }
            if state == .matched {
                session.defaults.removeObject(forKey: CommunityPortalLogin.passwordAttemptedKey)
                let firstMatch = !session.defaults.bool(forKey: CommunityPortalLogin.historyEnabledKey)
                session.defaults.set(true, forKey: CommunityPortalLogin.historyEnabledKey)
                if firstMatch || url == CommunityPortalDestination.history.url {
                    Task { await manager.refreshMyReservations() }
                }
            } else if state == .differentAccount || state == .guest {
                session.defaults.removeObject(forKey: CommunityPortalLogin.historyEnabledKey)
                manager.forgetCommunityHistory()
            }
            if state == .guest && !manager.settings.autoLoginEnabled { account = .disabled }
            else { account = state }
            // Leave manual booking to a signed-in visitor with no local identity. For saved accounts
            // the account on the school's session must match the local card number or student ID.
            let allowed = state == .matched || state == .manual
            if needsReturn && (allowed || (state == .guest && destination != .history && booking == nil)) {
                needsReturn = false
                if webView.url != destination.url { visit(destination.url); return }
            }
            if allowed { booking?.pageReady(webView) }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if action.sourceFrame.securityOrigin.host.lowercased() == "authserver.szu.edu.cn",
           !["GET", "HEAD"].contains(action.request.httpMethod ?? "GET"),
           !CampusWebPage.cas.allows(action.request.url) {
            decisionHandler(.cancel)
            return
        }
        // Subframes do not acquire app privileges. Keep new windows and top-level navigation on school origins.
        if let frame = action.targetFrame, !frame.isMainFrame { decisionHandler(.allow); return }
        guard let url = action.request.url, CommunityPortalPolicy.permits(url) else {
            message = "此链接不在学校预约或统一身份认证域内。可返回所选页面，或从企业微信继续。"
            decisionHandler(.cancel)
            return
        }
        if action.targetFrame == nil {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated { webView.load(action.request) }
            return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        guard response.isForMainFrame else { decisionHandler(.allow); return }
        guard let url = response.response.url, CommunityPortalPolicy.permits(url) else {
            message = "页面跳转到了其他站点，已停止打开。"
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        message = nil
        examined = nil
        if let url = webView.url, let host = url.host { location = (url.scheme?.uppercased() ?? "") + " · " + host }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { pageReady() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    private func failed(_ error: Error) {
        let e = error as NSError
        guard !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled),
              !(e.domain == WKError.errorDomain && e.code == 102) else { return }
        account = .unavailable
        message = "学校页面未能加载。请连接可信校园网后重试，或从企业微信工作台进入学生事务服务中心。"
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        message = "学校页面已停止响应。请重新打开所选页面。"
    }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        guard frame.isMainFrame, let url = frame.request.url, CommunityPortalPolicy.permits(url),
              url.host == "swzx.szu.edu.cn", let window = webView.window else { completionHandler(nil); return }
        let panel = NSOpenPanel()
        panel.message = "选择要交给学校的面试邀请凭证"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.beginSheetModal(for: window) { result in completionHandler(result == .OK ? panel.urls : nil) }
    }
}

private struct CommunityWebContent: NSViewRepresentable {
    let browser: CommunityPortalBrowser
    func makeNSView(context: Context) -> WKWebView { browser.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

private struct CommunityPortalPage: View {
    let destination: CommunityPortalDestination
    @ObservedObject var browser: CommunityPortalBrowser
    let booking: CommunityBookingHandoff?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button("重新打开") { browser.start() }
                    if browser.account == .differentAccount {
                        Button("重新连接账号") { browser.reconnect() }
                    } else {
                        if browser.account == .disabled, browser.session.manager.authManager.hasSavedCredentials {
                            Button("用已存账号登录") { Task { await browser.beginLogin(automatic: false, useSavedOnce: true) } }
                        }
                        Button("学校登录") { Task { await browser.beginLogin(automatic: false) } }
                    }
                    Spacer()
                    Button("用浏览器打开") { NSWorkspace.shared.open(destination.url) }
                }
                Text(browser.account.title).font(.callout)
                if let booking { CommunityBookingBanner(handoff: booking) }
                Text("学校场地页使用 HTTP，请在可信校园网使用。登录、材料和预约由学校受理。")
                    .font(.caption).foregroundStyle(.secondary)
                if !browser.location.isEmpty {
                    Text(browser.location).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if let message = browser.message { Text(message).font(.callout).foregroundStyle(.orange) }
            }.padding(10)
            Divider()
            if browser.account == .differentAccount {
                ContentUnavailableView("请核对校园账号", systemImage: "person.crop.circle.badge.exclamationmark",
                                       description: Text("旧会话已停止办理。重新连接后会使用助手设置中保存的账号。"))
            } else {
                CommunityWebContent(browser: browser)
            }
        }

    }
}
