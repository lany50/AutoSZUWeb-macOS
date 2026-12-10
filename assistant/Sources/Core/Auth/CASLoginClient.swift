import Foundation

/// Result of a silent SZU Unified Authentication (CAS) sign-in.
public enum CASLoginOutcome: Equatable, Sendable {
    /// Authenticated; redirects were followed until the target application answered.
    case authenticated(finalURL: URL?)
    /// The account requires a human-solved CAPTCHA / slider — never bypassed.
    case captchaRequired
    /// Password accepted, but the school demands a second factor (企业微信推送 / 短信验证码).
    case secondFactorRequired
    /// The server rejected the credentials. Callers must stop retrying to protect the account.
    case badCredentials(String)
    /// Anything else (network, parsing, unknown server state).
    case failed(String)
}

/// Pure-HTTP SZU CAS client.
///
/// Replaces the previous off-screen `WKWebView` form automation, which depended on
/// invisible-window JavaScript timers and a brittle DOM walk (and therefore timed out
/// silently). This implementation talks to the same official endpoints a browser uses:
///
/// 1. `GET  /authserver/login?service=…` → extracts `execution` and `pwdEncryptSalt`
/// 2. `GET  /authserver/checkNeedCaptcha.htl?username=…` → aborts early when a CAPTCHA is required
/// 3. `POST /authserver/login` with the official `encryptPassword()` ciphertext
public final class CASLoginClient: Sendable {
    public struct Config: Sendable {
        public let loginURL: URL
        public let checkCaptchaURL: URL
        public let userAgent: String

        public init(
            loginURL: URL = URL(string: "https://authserver.szu.edu.cn/authserver/login")!,
            checkCaptchaURL: URL = URL(string: "https://authserver.szu.edu.cn/authserver/checkNeedCaptcha.htl")!,
            userAgent: String = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        ) {
            self.loginURL = loginURL
            self.checkCaptchaURL = checkCaptchaURL
            self.userAgent = userAgent
        }
    }

    public static let shared = CASLoginClient()

    private let session: URLSession
    private let config: Config

    public init(session: URLSession = .shared, config: Config = Config()) {
        self.session = session
        self.config = config
    }

    /// Signs in and follows all redirects until the `service` application answers.
    public func login(
        username: String,
        password: String,
        serviceURL: URL,
        rememberDevice: Bool = true
    ) async -> CASLoginOutcome {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, !password.isEmpty else {
            return .failed("账号或密码为空")
        }

        // ── Step 1: fetch the login form so CAS issues its session + we learn the salt ──
        guard CampusWebPage.casLogin.allows(config.loginURL), CampusWebPage.sports.allows(serviceURL),
              var components = URLComponents(url: config.loginURL, resolvingAgainstBaseURL: false) else {
            return .failed("认证地址无效")
        }
        components.queryItems = [URLQueryItem(name: "service", value: serviceURL.absoluteString)]
        guard let formURL = components.url else {
            return .failed("认证地址无效")
        }

        let formHTML: String
        do {
            formHTML = try await getString(formURL)
        } catch {
            return .failed("无法连接统一身份认证（\(Self.shortError(error))）")
        }

        guard let execution = Self.firstCapture(
            in: formHTML,
            patterns: [
                #"name=["']execution["']\s+value=["']([^"']+)["']"#,
                #"id=["']execution["']\s+name=["']execution["']\s+value=["']([^"']+)["']"#,
                #"value=["']([^"']+)["']\s+id=["']execution["']"#,
            ]
        ) else {
            return .failed("未识别认证表单（页面结构已变化）")
        }
        let salt = Self.firstCapture(
            in: formHTML,
            patterns: [
                #"id=["']pwdEncryptSalt["']\s+value=["']([^"']*)["']"#,
                #"name=["']pwdEncryptSalt["']\s+value=["']([^"']*)["']"#,
            ]
        ) ?? ""
        let lt = Self.firstCapture(
            in: formHTML,
            patterns: [#"name=["']lt["']\s+id=["']lt["']\s+value=["']([^"']*)["']"#, #"id=["']lt["'][^>]*value=["']([^"']*)["']"#]
        ) ?? ""

        // ── Step 2: CAPTCHA pre-check (never bypassed, never guessed) ──────────────
        if await needsCaptcha(username: trimmedUser) {
            return .captchaRequired
        }

        // ── Step 3: submit the encrypted form exactly like the official page does ──
        let encrypted = CASPasswordCipher.encrypt(password: password, salt: salt)
        var formItems: [(String, String)] = [
            ("username", trimmedUser),
            ("password", encrypted),
            ("captcha", ""),
            ("_eventId", "submit"),
            ("cllt", "userNameLogin"),
            ("dllt", "generalLogin"),
            ("lt", lt),
            ("execution", execution),
            ("rmShown", "1"),
        ]
        if !salt.isEmpty {
            formItems.append(("pwdEncryptSalt", salt))
        }
        if rememberDevice {
            formItems.append(("rememberMe", "true"))
        }

        var post = URLRequest(url: config.loginURL)
        post.httpMethod = "POST"
        post.timeoutInterval = 18
        post.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        post.setValue(config.userAgent, forHTTPHeaderField: "User-Agent")
        post.setValue(config.loginURL.absoluteString, forHTTPHeaderField: "Referer")
        post.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        post.httpBody = Self.formEncode(formItems).data(using: .utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: post, delegate: CampusRedirectPolicy.casHandoff)
        } catch {
            return .failed("提交认证失败（\(Self.shortError(error))）")
        }

        guard let http = response as? HTTPURLResponse else {
            return .failed("认证服务返回无效响应")
        }
        let finalURL = http.url
        guard (200..<300).contains(http.statusCode) else {
            return .failed("统一身份认证未完成（HTTP \(http.statusCode)）")
        }
        let body = String(data: data, encoding: .utf8) ?? ""

        if CampusWebPage.cas.allows(finalURL) {
            // Still on CAS → rejected credentials, a CAPTCHA, or a second-factor challenge.
            if let tip = Self.extractCASErrorTip(from: body), !tip.isEmpty {
                if tip.contains("验证码") { return .captchaRequired }
                return .badCredentials(tip)
            }
            if Self.looksLikeSecondFactorChallenge(body) {
                return .secondFactorRequired
            }
            if body.contains("验证码") && (body.contains("captchaErrorTip") || body.contains("showErrorTip")) {
                return .captchaRequired
            }
            return .badCredentials("统一身份认证未通过（请检查学号与密码）")
        }

        guard CampusWebPage.sports.allows(finalURL) else {
            return .failed("登录未返回学校体育场馆页面")
        }

        return .authenticated(finalURL: finalURL)
    }

    /// Re-establishes an eHall session from an existing `CASTGC` (「7 天免登录」票据) without
    /// touching the password.
    public func reuseTicketIfPossible(serviceURL: URL) async -> Bool {
        guard CampusWebPage.casLogin.allows(config.loginURL), CampusWebPage.sports.allows(serviceURL),
              var components = URLComponents(url: config.loginURL, resolvingAgainstBaseURL: false) else {
            return false
        }
        components.queryItems = [URLQueryItem(name: "service", value: serviceURL.absoluteString)]
        guard let url = components.url else { return false }

        let hasTicket = HTTPCookieStorage.shared.cookies(for: config.loginURL)?.contains { cookie in
            cookie.name == "CASTGC" && !cookie.value.isEmpty
        } ?? false
        guard hasTicket else { return false }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue(config.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await session.data(for: request, delegate: CampusRedirectPolicy.casHandoff),
              let http = response as? HTTPURLResponse else {
            return false
        }
        return (200..<300).contains(http.statusCode) && CampusWebPage.sports.allows(http.url)
    }

    // MARK: - Helpers

    private func needsCaptcha(username: String) async -> Bool {
        guard CampusWebPage.cas.allows(config.checkCaptchaURL),
              var components = URLComponents(url: config.checkCaptchaURL, resolvingAgainstBaseURL: false) else {
            return false
        }
        components.queryItems = [URLQueryItem(name: "username", value: username)]
        guard let url = components.url else { return false }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(config.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        guard let (data, response) = try? await session.data(for: request, delegate: CampusRedirectPolicy.stop),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url == request.url, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return (object["isNeed"] as? Bool) ?? ((object["isNeed"] as? NSNumber)?.boolValue ?? false)
    }

    private func getString(_ url: URL) async throws -> String {
        var lastError: Error = URLError(.cannotConnectToHost)
        for attempt in 0..<3 {
            var request = URLRequest(url: url)
            request.timeoutInterval = attempt == 0 ? 15 : 20
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue(config.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await session.data(for: request, delegate: CampusRedirectPolicy.stop)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      CampusWebPage.casLogin.allows(http.url) else { throw URLError(.badServerResponse) }
                return String(data: data, encoding: .utf8) ?? ""
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(for: .milliseconds(400))
                }
            }
        }
        throw lastError
    }

    static func firstCapture(in text: String, patterns: [String]) -> String? {
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = regex.firstMatch(in: text, options: [], range: range),
               match.numberOfRanges > 1,
               let captured = Range(match.range(at: 1), in: text) {
                let value = String(text[captured]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    /// Detects the multi-factor step (企业微信推送确认 / 短信验证码) that SZU shows when the
    /// device is not trusted. Treated as "needs the human", never as a wrong password.
    static func looksLikeSecondFactorChallenge(_ html: String) -> Bool {
        let markers = [
            "dynamicCode",          // 短信验证码输入框
            "二次验证", "二次认证", "双重认证",
            "企业微信", "multifactor", "MULTIFACTOR",
            "mfa", "MFA",
            "请选择验证方式",
        ]
        let hit = markers.contains { html.contains($0) }
        // The plain login page also contains the 短信 tab, so require an explicit challenge hint.
        let challengeHint = html.contains("二次") || html.contains("企业微信推送")
            || html.contains("验证方式") || html.contains("multifactor")
        return hit && challengeHint
    }

    static func extractCASErrorTip(from html: String) -> String? {
        for id in ["showErrorTip", "pwdErrorTip", "nameErrorTip", "captchaErrorTip", "showWarnTip"] {
            let patterns = [
                #"id=["']\#(id)["'][^>]*>([^<]{1,120})<"#,
                #"id=["']\#(id)["'][^>]*>\s*<[^>]*>([^<]{1,120})<"#,
            ]
            if let text = firstCapture(in: html, patterns: patterns) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        for phrase in ["密码有误", "用户名或密码", "账号或密码", "密码错误", "用户不存在", "账户被锁定", "密码已过期"] {
            if html.contains(phrase) { return phrase }
        }
        return nil
    }

    static func formEncode(_ items: [(String, String)]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=%")
        return items
            .map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }
            .joined(separator: "&")
    }

    static func shortError(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet: return "网络已断开"
            case NSURLErrorTimedOut: return "连接超时"
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost: return "无法解析认证服务器"
            default: return "网络错误 \(ns.code)"
            }
        }
        return ns.localizedDescription
    }
}
