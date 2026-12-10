import Foundation
import WebKit

/// Matches only the origin and paths used by this portal. Query strings and hash routes
/// never establish a site's identity. Keep the WebKit execution-time check in sync.
struct CampusWebPage: Sendable {
    let origin: String
    let paths: [String]
    let directory: String?

    init(_ origin: String, paths: [String] = [], directory: String? = nil) {
        self.origin = origin
        self.paths = paths
        self.directory = directory
    }

    static let casLogin = Self("https://authserver.szu.edu.cn", paths: ["/authserver/login"])
    static let cas = Self("https://authserver.szu.edu.cn", directory: "/authserver/")
    static let sports = Self("https://ehall.szu.edu.cn", directory: "/qljfwapp/sys/lwSzuCgyy/")
    static let ehall = Self("https://ehall.szu.edu.cn", directory: "/")
    static let ecard = Self("https://ecard.szu.edu.cn", directory: "/")

    static func library(proxy: Bool, api: Bool = false) -> Self {
        let origin = proxy ? LiveLibraryProvider.ezproxyBaseURL : LiveLibraryProvider.campusBaseURL
        return api ? Self(origin, directory: "/ic-web/") : Self(origin, paths: ["/", "/index.html"])
    }

    func allows(_ url: URL?) -> Bool {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil, scheme == "http" || scheme == "https" else { return false }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        let suffix = port == (scheme == "https" ? 443 : 80) ? "" : ":\(port)"
        guard "\(scheme)://\(host)\(suffix)" == origin else { return false }
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        guard !path.contains("%"), !path.contains("\\"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return false }
        return paths.contains(path) || (directory.map { path.hasPrefix($0) } ?? false)
    }

    /// Native checks alone can race a navigation. Execute this guard in the destination
    /// document before reading page state or writing any native value into the DOM.
    var documentCheck: String {
        let allowedPaths = paths.map { "'\($0)'" }.joined(separator: ",")
        let directoryCheck = directory.map { " || u.pathname.startsWith('\($0)')" } ?? ""
        return """
        (() => {
          if (window !== window.top || window.location.origin !== '\(origin)') return false;
          const u = new URL(window.location.href);
          return u.origin === '\(origin)' && !u.username && !u.password &&
            !u.pathname.includes('%') && ([\(allowedPaths)].includes(u.pathname)\(directoryCheck));
        })()
        """
    }

    /// Nil frame is WebKit's main frame. Use an isolated content world by default so
    /// credentials passed as arguments stay outside the page's JavaScript environment.
    @MainActor
    func evaluate(_ body: String, in webView: WKWebView, arguments: [String: Any] = [:],
                  world: WKContentWorld = .defaultClient) async throws -> Any? {
        guard allows(webView.url) else { return nil }
        let result = try await webView.callAsyncJavaScript(
            "if (!(\(documentCheck))) return null;\n" + body,
            arguments: arguments, in: nil, contentWorld: world
        )
        guard allows(webView.url) else { return nil }
        return result
    }
}

/// Fixed API and login-form requests have no reason to forward tokens, cookies or
/// passwords on a redirect. CAS alone needs to navigate between its two official sites.
final class CampusRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    static let stop = CampusRedirectPolicy(allowCASHandoff: false)
    static let casHandoff = CampusRedirectPolicy(allowCASHandoff: true)
    private let allowCASHandoff: Bool

    private init(allowCASHandoff: Bool) { self.allowCASHandoff = allowCASHandoff }

    func redirectedRequest(_ request: URLRequest) -> URLRequest? {
        guard allowCASHandoff, request.httpMethod == "GET", request.httpBody == nil,
              request.httpBodyStream == nil, let url = request.url,
              CampusWebPage.cas.allows(url) || CampusWebPage.ehall.allows(url) else { return nil }
        // Rebuild without forwarded headers. URLSession applies the destination's own cookies.
        var next = URLRequest(url: url)
        next.timeoutInterval = request.timeoutInterval
        if let agent = request.value(forHTTPHeaderField: "User-Agent") {
            next.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        return next
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(redirectedRequest(request))
    }
}
