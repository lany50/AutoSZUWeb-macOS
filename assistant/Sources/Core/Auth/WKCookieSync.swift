import Foundation
import WebKit

/// Bridges cookies between `URLSession` / `HTTPCookieStorage` and the shared `WKWebsiteDataStore`.
///
/// Two problems this solves:
/// 1. Providers read their `Cookie` header from WebKit, but pure-HTTP auto-login stores
///    cookies in `HTTPCookieStorage` — without merging, a valid HTTP session looked logged-out.
/// 2. After a silent HTTP sign-in, opening the official page in a `WKWebView` used to show the
///    login screen again. Publishing cookies into WebKit keeps both worlds in sync.
public enum CookieBridge {
    /// Cookie header for a request, merging both stores (WebKit wins on duplicate names).
    @MainActor
    public static func mergedCookieHeader(for url: URL) async -> String? {
        var ordered: [(String, String)] = []
        var seen = Set<String>()

        let wkCookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for cookie in wkCookies where matches(cookie: cookie, url: url) {
            guard !seen.contains(cookie.name) else { continue }
            seen.insert(cookie.name)
            ordered.append((cookie.name, cookie.value))
        }

        if let shared = HTTPCookieStorage.shared.cookies(for: url) {
            for cookie in shared where matches(cookie: cookie, url: url) {
                guard !seen.contains(cookie.name) else { continue }
                seen.insert(cookie.name)
                ordered.append((cookie.name, cookie.value))
            }
        }

        guard !ordered.isEmpty else { return nil }
        return ordered.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
    }

    /// Copies every non-expired `HTTPCookieStorage` cookie into the WebKit cookie store so the
    /// embedded official pages reuse the silent sign-in.
    @MainActor
    public static func publishSharedCookiesToWebKit() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let now = Date()
        let candidates = (HTTPCookieStorage.shared.cookies ?? []).filter { cookie in
            guard let expires = cookie.expiresDate else { return true }
            return expires > now
        }
        for cookie in candidates {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                store.setCookie(cookie) { continuation.resume() }
            }
        }
    }

    /// Copies WebKit cookies back into `HTTPCookieStorage` (manual login inside a `WKWebView`).
    @MainActor
    public static func importWebKitCookiesToSharedStorage() async {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for cookie in cookies {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
    }

    public static func clearSharedCookies() {
        guard let cookies = HTTPCookieStorage.shared.cookies else { return }
        for cookie in cookies {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
    }

    static func matches(cookie: HTTPCookie, url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if let expires = cookie.expiresDate, expires < Date() { return false }
        let isSecureRequest = url.scheme?.lowercased() == "https"
        if cookie.isSecure && !isSecureRequest { return false }

        let cookieDomain = cookie.domain.lowercased()
        let domainMatches: Bool
        if cookieDomain.hasPrefix(".") {
            let bare = String(cookieDomain.dropFirst())
            domainMatches = host == bare || host.hasSuffix(cookieDomain)
        } else {
            domainMatches = host == cookieDomain
        }
        guard domainMatches else { return false }

        let path = url.path.isEmpty ? "/" : url.path
        let cookiePath = cookie.path
        return path == cookiePath || (path.hasPrefix(cookiePath) && (cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).first == "/"))
    }
}

/// Backwards-compatible facade used by the providers.
public enum WKCookieSync {
    @MainActor
    public static func cookieHeader(for url: URL) async -> String? {
        await CookieBridge.mergedCookieHeader(for: url)
    }
}
