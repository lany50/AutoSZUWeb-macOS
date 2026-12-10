import Foundation

/// Reads the signed-in SZU eHall identity (`USERID` / `USER_INFO`) after a CAS sign-in.
///
/// The `qljfwapp` page bootstrap embeds the identity as globals, which is exactly what the
/// official page uses. Historically the app only read those globals from a `WKWebView`;
/// this probe does the same read over plain HTTP so no hidden browser is required.
public enum EhallSessionProbe {
    public static let sportsEntryURL = URL(
        string: "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/index.do?t_s=1705628616858#/sportVenue"
    )!

    public static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    /// Loads the sports app page and extracts the identity from the bootstrap data.
    /// Returns `nil` when the page is a CAS redirect or contains no identity.
    public static func resolveIdentity(session: URLSession = .shared) async -> (identity: SportsUserIdentity?, redirectedToLogin: Bool) {
        var request = URLRequest(url: sportsEntryURL)
        request.timeoutInterval = 15
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await session.data(for: request, delegate: CampusRedirectPolicy.stop),
              let http = response as? HTTPURLResponse else {
            return (nil, false)
        }
        if CampusWebPage.cas.allows(http.url) || (300..<400).contains(http.statusCode) {
            return (nil, true)
        }
        guard (200..<300).contains(http.statusCode), CampusWebPage.sports.allows(http.url) else { return (nil, false) }
        let html = String(data: data, encoding: .utf8) ?? ""
        return (parseIdentity(fromHTML: html), false)
    }

    /// Extracts `USERID` / `USER_INFO.userName` from a `qljfwapp` page.
    public static func parseIdentity(fromHTML html: String) -> SportsUserIdentity? {
        let userId = CASLoginClient.firstCapture(
            in: html,
            patterns: [
                #"USERID\s*[:=]\s*["']([0-9A-Za-z_]+)["']"#,
                #""USERID"\s*:\s*"([0-9A-Za-z_]+)""#,
                #"userId\s*[:=]\s*["']([0-9A-Za-z_]+)["']"#,
                #"USERID\s*[:=]\s*([0-9]{4,})"#,
            ]
        ) ?? ""

        let userName = CASLoginClient.firstCapture(
            in: html,
            patterns: [
                #"USER_INFO\s*=\s*\{[^}]*?"userName"\s*:\s*"([^"]+)""#,
                #"USER_INFO\s*=\s*\{[^}]*?userName[\"']?\s*:\s*["']([^"']+)["']"#,
                #""userName"\s*:\s*"([^"]+)""#,
                #"USERNAME\s*[:=]\s*["']([^"']+)["']"#,
            ]
        ) ?? ""

        guard !userId.isEmpty || !userName.isEmpty else { return nil }
        return SportsUserIdentity(userId: userId, userName: userName)
    }

    /// Cheap authenticated-health probe used to decide whether we still hold a valid session.
    public static func isAuthenticated(session: URLSession = .shared) async -> Bool {
        guard let url = URL(string: "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/sportVenue/getSportVenueData.do") else {
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request, delegate: CampusRedirectPolicy.stop),
              let http = response as? HTTPURLResponse else {
            return false
        }
        guard CampusWebPage.sports.allows(http.url) else { return false }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("text/html") { return false }
        return (200..<300).contains(http.statusCode) && !data.isEmpty
    }
}
