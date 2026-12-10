import Foundation

/// Pure-HTTP login for the SZU Library IC reservation portal (`/ic-web`).
///
/// Verified contract (probed against the live portal):
/// ```
/// GET  /ic-web/login/publicKey
///      → { "code": 0, "data": { "publicKey": "<X.509 SPKI base64>", "nonceStr": "<32 hex>" } }
/// POST /ic-web/login            (application/json)
///      { "logonName": "...", "password": "<RSA(密码 + ";" + nonceStr)>",
///        "captcha": "", "privacy": true, "consoleType": 16 }
///      → { "code": 0, "data": { "token": "...", "accNo": 123, "trueName": "...", ... } }
///      → { "code": 301, "message": "账号或密码不正确" }        // wrong credentials
///      → { "code": 100, "message": "请求参数错误" }            // malformed request
/// ```
/// Because the portal's RSA key is fetched per login attempt, the client-side JSEncrypt
/// step is reproduced faithfully instead of being hardcoded.
public final class LibraryAccountLoginClient: Sendable {
    public enum Outcome: Equatable, Sendable {
        case succeeded(CapturedLibrarySession)
        case badCredentials(String)
        case captchaRequired(String)
        case unreachable(String)
    }

    public static let shared = LibraryAccountLoginClient()

    private let session: URLSession
    private let userAgent: String

    public init(
        session: URLSession = .shared,
        userAgent: String = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    ) {
        self.session = session
        self.userAgent = userAgent
    }

    public func login(
        account: String,
        password: String,
        useOffCampusProxy: Bool
    ) async -> Outcome {
        let trimmed = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !password.isEmpty else {
            return .badCredentials("请填写校园卡号/学号与密码")
        }

        let base = useOffCampusProxy
            ? LiveLibraryProvider.ezproxyBaseURL
            : LiveLibraryProvider.campusBaseURL
        guard let keyURL = URL(string: "\(base)/ic-web/login/publicKey") else {
            return .unreachable("图书馆地址无效")
        }

        // ── Step 1: per-attempt RSA public key + nonce ──────────────────────────
        let keyPayload: (publicKey: String, nonce: String)
        do {
            keyPayload = try await fetchPublicKey(keyURL)
        } catch {
            return .unreachable(useOffCampusProxy
                ? "无法连接图书馆校外代理（\(CASLoginClient.shortError(error))）"
                : "无法连接图书馆服务器，可能不在校园网（\(CASLoginClient.shortError(error))）")
        }

        // ── Step 2: RSA(密码 + ";" + nonce), matching JSEncrypt ─────────────────
        let ciphertext: String
        do {
            ciphertext = try RSAEncryptor.encryptPKCS1Base64(
                password + ";" + keyPayload.nonce,
                spkiBase64: keyPayload.publicKey
            )
        } catch {
            return .unreachable("密码加密失败（\(error)）")
        }

        guard let loginURL = URL(string: "\(base)/ic-web/login") else {
            return .unreachable("图书馆登录地址无效")
        }
        var request = URLRequest(url: loginURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "lan")
        request.setValue("\(base)/", forHTTPHeaderField: "Origin")
        request.setValue("\(base)/", forHTTPHeaderField: "Referer")
        let body: [String: Any] = [
            "logonName": trimmed,
            "password": ciphertext,
            "captcha": "",
            "privacy": true,
            "consoleType": 16,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let data: Data
        do {
            (data, _) = try await checkedData(for: request)
        } catch {
            return .unreachable("图书馆登录请求失败（\(CASLoginClient.shortError(error))）")
        }

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unreachable("图书馆登录响应无法解析")
        }
        let code = (root["code"] as? NSNumber)?.intValue ?? -1
        let message = (root["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard code == 0, let payload = root["data"] as? [String: Any] else {
            switch code {
            case 301, 302:
                return .badCredentials(message.isEmpty ? "账号或密码不正确" : message)
            case 100:
                return .unreachable("图书馆登录参数被拒绝（\(message)）")
            case 300:
                return .badCredentials("登录状态异常，请重试")
            default:
                if message.contains("验证码") { return .captchaRequired(message) }
                return .badCredentials(message.isEmpty ? "图书馆登录失败（code \(code)）" : message)
            }
        }

        let token = (payload["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty else {
            return .badCredentials("图书馆登录成功但未返回会话令牌")
        }
        let trueName = (payload["trueName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let logonName = (payload["logonName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let accNo = (payload["accNo"] as? NSNumber)?.intValue
        let hint: String? = {
            if let trueName, !trueName.isEmpty { return trueName }
            if let logonName, !logonName.isEmpty { return logonName }
            return nil
        }()

        return .succeeded(
            CapturedLibrarySession(
                token: token,
                accNo: (accNo ?? 0) > 0 ? accNo : nil,
                displayName: hint,
                usedOffCampusProxy: useOffCampusProxy
            )
        )
    }

    /// Confirms a captured token is actually accepted by `/ic-web/auth/userInfo`.
    public func verify(token: String, useOffCampusProxy: Bool) async -> ICUserInfoSnapshot? {
        let base = useOffCampusProxy
            ? LiveLibraryProvider.ezproxyBaseURL
            : LiveLibraryProvider.campusBaseURL
        guard let url = URL(string: "\(base)/ic-web/auth/userInfo") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "lan")
        request.setValue(token, forHTTPHeaderField: "token")
        guard let (data, _) = try? await checkedData(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = (root["code"] as? NSNumber)?.intValue, code == 0,
              let payload = root["data"] as? [String: Any] else {
            return nil
        }
        return ICUserInfoSnapshot(
            accNo: (payload["accNo"] as? NSNumber)?.intValue,
            trueName: payload["trueName"] as? String,
            logonName: payload["logonName"] as? String
        )
    }

    public struct ICUserInfoSnapshot: Sendable, Equatable {
        public let accNo: Int?
        public let trueName: String?
        public let logonName: String?
    }

    private func checkedData(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard CampusWebPage.library(proxy: false, api: true).allows(request.url)
                || CampusWebPage.library(proxy: true, api: true).allows(request.url) else { throw URLError(.badURL) }
        let (data, response) = try await session.data(for: request, delegate: CampusRedirectPolicy.stop)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url == request.url else { throw URLError(.badServerResponse) }
        return (data, response)
    }

    private func fetchPublicKey(_ url: URL) async throws -> (String, String) {
        var lastError: Error = URLError(.cannotConnectToHost)
        // The campus IC server occasionally stalls the first connection after wake-from-sleep;
        // one short retry avoids a pointless fallback to the WebView path.
        for attempt in 0..<3 {
            var request = URLRequest(url: url)
            request.timeoutInterval = attempt == 0 ? 10 : 14
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            request.setValue("1", forHTTPHeaderField: "lan")
            do {
                let (data, _) = try await checkedData(for: request)
                guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let payload = root["data"] as? [String: Any],
                      let publicKey = payload["publicKey"] as? String,
                      let nonce = payload["nonceStr"] as? String,
                      !publicKey.isEmpty else {
                    throw URLError(.cannotParseResponse)
                }
                return (publicKey, nonce)
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(for: .milliseconds(350))
                }
            }
        }
        throw lastError
    }
}
