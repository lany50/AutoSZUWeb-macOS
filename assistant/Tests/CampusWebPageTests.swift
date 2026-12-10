import XCTest
import WebKit
@testable import SZUReservationAssistant

final class CampusWebPageTests: XCTestCase {
    func testOnlyExpectedURLsEnablePortalAssistance() {
        let cas = CampusWebPage.casLogin
        let sports = CampusWebPage.sports
        XCTAssertTrue(cas.allows(URL(string: "https://authserver.szu.edu.cn:443/authserver/login?type=dynamicLogin")))
        XCTAssertTrue(sports.allows(EhallSessionProbe.sportsEntryURL))
        for text in ["http://authserver.szu.edu.cn/authserver/login",
                     "https://authserver.szu.edu.cn:8443/authserver/login",
                     "https://authserver.szu.edu.cn.invalid/authserver/login",
                     "https://unexpected.invalid/?next=https://authserver.szu.edu.cn/authserver/login",
                     "https://authserver.szu.edu.cn/authserver/login/extra",
                     "https://test@authserver.szu.edu.cn/authserver/login"] {
            XCTAssertFalse(cas.allows(URL(string: text)), text)
        }
        XCTAssertFalse(sports.allows(URL(string: "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyyElsewhere/")))
        XCTAssertFalse(sports.allows(URL(string: "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/../other/")))
        XCTAssertFalse(sports.allows(URL(string: "https://ehall.szu.edu.cn/qljfwapp/sys/lwSzuCgyy/%2e%2e/")))
        let campus = CampusWebPage.library(proxy: false)
        let proxy = CampusWebPage.library(proxy: true)
        XCTAssertTrue(campus.allows(URL(string: LiveLibraryProvider.campusBaseURL + "/#/ic")))
        XCTAssertTrue(proxy.allows(URL(string: LiveLibraryProvider.ezproxyBaseURL + "/#/ic")))
        XCTAssertFalse(campus.allows(URL(string: "http://172.31.3.96/#/ic")))
        XCTAssertFalse(proxy.allows(URL(string: "http://login.ezproxy.lib.szu.edu.cn/#/ic")))
        XCTAssertFalse(proxy.allows(URL(string: LiveLibraryProvider.campusBaseURL)))
        XCTAssertFalse(campus.allows(URL(string: LiveLibraryProvider.campusBaseURL + "/ic-web/login")))
        XCTAssertTrue(CampusWebPage.library(proxy: false, api: true).allows(URL(string: LiveLibraryProvider.campusBaseURL + "/ic-web/login")))
        XCTAssertFalse(CampusWebPage.ecard.allows(URL(string: "http://ecard.szu.edu.cn/homeLogin.action")))
    }

    func testCASHandoffOnlyAllowsCleanGETRequestsToOfficialSites() throws {
        let policy = CampusRedirectPolicy.casHandoff
        var request = URLRequest(url: EhallSessionProbe.sportsEntryURL)
        request.setValue("fixture", forHTTPHeaderField: "Cookie")
        request.setValue("fixture", forHTTPHeaderField: "token")
        request.setValue("fixture", forHTTPHeaderField: "Authorization")
        let clean = try XCTUnwrap(policy.redirectedRequest(request))
        XCTAssertNil(clean.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(clean.value(forHTTPHeaderField: "token"))
        XCTAssertNil(clean.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(CampusRedirectPolicy.stop.redirectedRequest(request))
        request.httpMethod = "POST"
        request.httpBody = Data("fixture".utf8)
        XCTAssertNil(policy.redirectedRequest(request))
        request.httpMethod = "GET"
        XCTAssertNil(policy.redirectedRequest(request))
        request.httpBody = nil
        request.url = URL(string: "https://unexpected.invalid/")
        XCTAssertNil(policy.redirectedRequest(request))
    }

    /// Everything is supplied from memory. No connections, shared cookies or real accounts.
    @MainActor
    func testWebKitRunsAssistanceOnlyInOfficialMainDocument() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        let observer = SimulatedNavigation()
        view.navigationDelegate = observer

        let official = URL(string: "https://authserver.szu.edu.cn/authserver/login")!
        let other = URL(string: "https://example.invalid/authserver/login")!
        let page = CampusWebPage.casLogin
        let body = """
        <input id="entry"><iframe srcdoc="<input id='entry'>"></iframe>
        """
        func load(_ url: URL) async throws {
            observer.done = expectation(description: "Simulated page ready")
            _ = view.loadSimulatedRequest(URLRequest(url: url), responseHTML: body)
            await fulfillment(of: [observer.done!], timeout: 8)
        }

        try await load(official)
        let fill = "document.querySelector('#entry').value = account; return true;"
        let applied = try await page.evaluate(fill, in: view, arguments: ["account": "fixture"])
        XCTAssertEqual(applied as? Bool, true)
        let state = try await view.evaluateJavaScript(
            "[document.querySelector('#entry').value, frames[0].document.querySelector('#entry').value]"
        ) as? [String]
        XCTAssertEqual(state, ["fixture", ""])
        // Exercise the execution-time guard inside an actual child frame independently
        // of Swift's URL check (the main view continues to show the allowed URL).
        let frameGuard = try await view.callAsyncJavaScript(
            "return frames[0].eval(source);", arguments: ["source": page.documentCheck], in: nil, contentWorld: .page
        )
        XCTAssertEqual(frameGuard as? Bool, false)

        try await load(other)
        let rejected = try await page.evaluate(fill, in: view, arguments: ["account": "fixture"])
        XCTAssertNil(rejected)
        let value = try await view.evaluateJavaScript("document.querySelector('#entry').value") as? String
        XCTAssertEqual(value, "")
    }

    func testCookiePathRequiresASegmentBoundary() {
        let cookie = HTTPCookie(properties: [.domain: "example.invalid", .path: "/app", .name: "test", .value: "fixture"])!
        XCTAssertTrue(CookieBridge.matches(cookie: cookie, url: URL(string: "https://example.invalid/app")!))
        XCTAssertTrue(CookieBridge.matches(cookie: cookie, url: URL(string: "https://example.invalid/app/list")!))
        XCTAssertFalse(CookieBridge.matches(cookie: cookie, url: URL(string: "https://example.invalid/app2")!))
    }
}

@MainActor
private final class SimulatedNavigation: NSObject, WKNavigationDelegate {
    var done: XCTestExpectation?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        done?.fulfill()
    }
}
