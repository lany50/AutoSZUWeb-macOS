import CryptoKit
import Foundation
import WebKit

enum CommunityAccountState: String {
    case checking, signingIn, matched, manual, guest, disabled, needsVerification, differentAccount, unavailable
    var title: String {
        switch self {
        case .checking: "正在核对学校账号…"
        case .signingIn: "正在通过学校统一身份认证登录…"
        case .matched: "学校已确认当前会话与你保存的校园账号一致。"
        case .manual: "当前使用在学校页面手动登录的账号。助手未保存可供核对的账号。"
        case .guest: "学校当前未登录。可点「学校登录」。"
        case .disabled: "自动登录已关闭。可点「学校登录」手动继续。"
        case .needsVerification: "请在下方学校页面完成登录或验证。助手不会重复提交密码。"
        case .differentAccount: "当前学校账号与助手里保存的账号不一致。请点「重新连接账号」再继续。"
        case .unavailable: "无法核对学校会话。请检查校园网，稍后重新打开。"
        }
    }
}

enum CommunityPortalLogin {
    static let callback = "http://swzx.szu.edu.cn/venue-api/login/cas"
    static let casLogin = URL(string: "https://authserver.szu.edu.cn/authserver/login")!
    static let historyEnabledKey = "communityPortal.historyVerified"
    static let profileKey = "communityPortal.browserProfile"
    static let ownerKey = "communityPortal.browserOwner"
    static let passwordAttemptedKey = "communityPortal.passwordSubmittedForService"

    static func loginURL(for destination: CommunityPortalDestination) -> URL {
        var parts = URLComponents(string: "http://swzx.szu.edu.cn/venue-api/login")!
        parts.queryItems = [.init(name: "front", value: destination.url.absoluteString)]
        return parts.url!
    }

    static func allowsAutomaticCAS(_ url: URL?) -> Bool {
        guard let url, CampusWebPage.casLogin.allows(url),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        return items.filter { $0.name == "service" }.map(\.value) == [callback]
    }

    static func expectedAccounts(_ credentials: StoredCampusCredentials?) -> [String] {
        guard let c = credentials else { return [] }
        return [c.campusCardNumber, c.studentId].filter { !$0.isEmpty }
    }

    static func compare(card: String, credentials: StoredCampusCredentials?) -> CommunityAccountState {
        let card = card.trimmingCharacters(in: .whitespacesAndNewlines)
        if card.isEmpty { return .guest }
        let accounts = expectedAccounts(credentials)
        if accounts.isEmpty { return .manual }
        return accounts.contains(card) ? .matched : .differentAccount
    }

    static func owner(_ credentials: StoredCampusCredentials?) -> String? {
        guard let c = credentials else { return nil }
        return SHA256.hash(data: Data((c.effectiveCASAccount + "\u{0}" + c.campusCardNumber).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func document(for url: URL?) -> CampusWebPage? {
        for origin in ["http://swzx.szu.edu.cn", "https://swzx.szu.edu.cn"] {
            let page = CampusWebPage(origin, paths: ["/", "/index.html"])
            if page.allows(url) { return page }
        }
        return nil
    }

    /// This is the venue frontend's own same-origin GET. No local identifier or password is
    /// ever an argument to a script on the HTTP venue page. Compare inside the Mac app.
    @MainActor
    static func current(in view: WKWebView, credentials: StoredCampusCredentials?) async -> CommunityAccountState {
        guard let page = document(for: view.url) else { return .unavailable }
        let js = """
        const abort = new AbortController();
        const timer = setTimeout(() => abort.abort(), 6500);
        try {
          const response = await fetch('/venue-api/user/current', {
            method:'GET', credentials:'same-origin', redirect:'error', cache:'no-store', signal:abort.signal
          });
          if (response.status === 401) return '';
          if (response.status !== 200) return null;
          const result = await response.json();
          if (result.status === 401) return '';
          if (result.status !== 200 || !result.data || typeof result.data !== 'object'
              || !Object.hasOwn(result.data, 'cardNo')) return null;
          const card = result.data.cardNo;
          if (card == null || card === '') return '';
          return (typeof card === 'string' || Number.isSafeInteger(card)) ? String(card) : null;
        } catch (_) { return null; } finally { clearTimeout(timer); }
        """
        guard let card = try? await page.evaluate(js, in: view) as? String else { return .unavailable }
        return compare(card: card, credentials: credentials)
    }

    /// Submit only the school's visible password form, on the HTTPS main document for
    /// the venue CAS service. The school's normal button performs its own validation,
    /// password transformation, CAPTCHA and second factor handling.
    enum FormReadiness: String { case ready, waiting, challenge, rejected, manual }

    private static let formCheck = """
        const u = new URL(location.href);
        const services = u.searchParams.getAll('service');
        const visible = x => {
          if (!x) return false; const r = x.getBoundingClientRect(), s = getComputedStyle(x);
          return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none';
        };
        const f = document.querySelector('form#pwdFromId');
        const user = f?.querySelector('input#username'), pass = f?.querySelector('input#password[type=password]');
        const button = f?.querySelector('#login_submit');
        const needsHuman = () => Array.from(document.querySelectorAll('#sliderCaptchaDiv,input#captcha,input#dynamicCode')).some(visible);
        const check = () => {
          if (services.length !== 1 || services[0] !== service) return 'manual';
          if (needsHuman()) return 'challenge';
          if (Array.from(document.querySelectorAll('#showErrorTip,#pwdErrorTip,#nameErrorTip,#captchaErrorTip'))
              .some(x => visible(x) && x.textContent.trim())) return 'rejected';
          if (!visible(f) || ![user,pass,button].every(visible)) return 'waiting';
          const target = new URL(f.action, u);
          // The school inserts the service query into the form action after the HTML loads.
          const query = [...target.searchParams];
          if (f.method.toLowerCase() !== 'post' || target.origin !== u.origin || target.pathname !== '/authserver/login' ||
              target.username || target.password || target.hash ||
              (query.length && !(query.length === 1 && query[0][0] === 'service' && query[0][1] === service)) ||
              (f.target && f.target !== '_self') || pass.value || (user.value && user.value !== account)) return 'manual';
          return 'ready';
        };
        """

    @MainActor
    static func readiness(in view: WKWebView, account: String) async -> FormReadiness {
        guard allowsAutomaticCAS(view.url) else { return .manual }
        let value = try? await CampusWebPage.casLogin.evaluate(formCheck + "\nreturn check();", in: view,
                           arguments: ["account": account, "service": callback]) as? String
        return value.flatMap(FormReadiness.init(rawValue:)) ?? .waiting
    }

    @MainActor
    static func submit(in view: WKWebView, credentials: StoredCampusCredentials) async -> Bool? {
        guard allowsAutomaticCAS(view.url) else { return false }
        let js = formCheck + """
        \nif (check() !== 'ready') return false;
        const update = (input,value) => {
          input.value=value;
          input.dispatchEvent(new Event('input',{bubbles:true}));
          input.dispatchEvent(new Event('change',{bubbles:true}));
        };
        update(user,account);
        user.dispatchEvent(new Event('blur',{bubbles:false}));
        if (needsHuman()) return false;
        update(pass,password);
        button.click();
        return true;
        """
        // nil can mean that a successful submit already navigated away; never retry it.
        return try? await CampusWebPage.casLogin.evaluate(js, in: view, arguments: [
            "service": callback, "account": credentials.effectiveCASAccount, "password": credentials.password
        ]) as? Bool
    }
}
