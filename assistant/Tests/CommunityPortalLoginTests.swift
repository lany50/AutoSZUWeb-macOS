import WebKit
import XCTest
@testable import SZUReservationAssistant

final class CommunityPortalLoginTests: XCTestCase {
    private let credentials = StoredCampusCredentials(campusCardNumber: "fixture-card", studentId: "fixture-student", password: "fixture-secret")

    func testCurrentAccountNeedsAnExactMatchWithTheSavedIdentity() {
        XCTAssertEqual(CommunityPortalLogin.compare(card: "", credentials: credentials), .guest)
        XCTAssertEqual(CommunityPortalLogin.compare(card: "fixture-card", credentials: credentials), .matched)
        XCTAssertEqual(CommunityPortalLogin.compare(card: "fixture-student", credentials: credentials), .matched)
        XCTAssertEqual(CommunityPortalLogin.compare(card: "other", credentials: credentials), .differentAccount)
        XCTAssertEqual(CommunityPortalLogin.compare(card: "fixture-card", credentials: nil), .manual)
        let other = StoredCampusCredentials(campusCardNumber: "other", studentId: "other", password: "fixture")
        XCTAssertNotEqual(CommunityPortalLogin.owner(credentials), CommunityPortalLogin.owner(other))
        XCTAssertNil(CommunityPortalLogin.owner(nil))
    }

    func testOnlyVenueServiceReceivesAutomaticCASInput() throws {
        let callback = CommunityPortalLogin.callback
        var components = try XCTUnwrap(URLComponents(url: CommunityPortalLogin.casLogin, resolvingAgainstBaseURL: false))
        components.queryItems = [.init(name: "service", value: callback)]
        XCTAssertTrue(CommunityPortalLogin.allowsAutomaticCAS(components.url))
        components.queryItems?.append(.init(name: "service", value: callback))
        XCTAssertFalse(CommunityPortalLogin.allowsAutomaticCAS(components.url))
        components.queryItems = [.init(name: "service", value: "http://swzx.szu.edu.cn/another-service")]
        XCTAssertFalse(CommunityPortalLogin.allowsAutomaticCAS(components.url))
        components.queryItems = [.init(name: "service", value: callback)]
        components.scheme = "http"
        XCTAssertFalse(CommunityPortalLogin.allowsAutomaticCAS(components.url))
        XCTAssertFalse(CommunityPortalLogin.allowsAutomaticCAS(CommunityPortalDestination.list.url))
        let front = try XCTUnwrap(URLComponents(url: CommunityPortalLogin.loginURL(for: .venue(5)), resolvingAgainstBaseURL: false))
        XCTAssertEqual(front.path, "/venue-api/login")
        XCTAssertEqual(front.queryItems, [.init(name: "front", value: CommunityPortalDestination.venue(5).url.absoluteString)])
    }

    @MainActor
    func testOfficialVisibleFormAndHumanChallengesStayDistinct() async throws {
        var components = URLComponents(url: CommunityPortalLogin.casLogin, resolvingAgainstBaseURL: false)!
        components.queryItems = [.init(name: "service", value: CommunityPortalLogin.callback)]
        let url = try XCTUnwrap(components.url)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 450), configuration: config)
        let delegate = FixtureNavigation()
        view.navigationDelegate = delegate

        func load(challenge: Bool = false, action: String = "/authserver/login") async {
            delegate.ready = expectation(description: "Official form fixture is ready")
            let html = """
              <div id="sliderCaptchaDiv"></div>
              <form id="pwdFromId" method="post" action="\(action)">
              <input id="username"><input type="password" id="password">
              <button type="button" id="login_submit" onclick="document.body.dataset.clicked='yes'">登录</button>
              \(challenge ? "<input id='captcha'>" : "")
              </form>
              """
            view.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
            await fulfillment(of: [delegate.ready!], timeout: 5)
        }
        await load(action: "/authserver/login?service=http%3A%2F%2Fswzx.szu.edu.cn%2Fvenue-api%2Flogin%2Fcas")
        let ready = await CommunityPortalLogin.readiness(in: view, account: credentials.effectiveCASAccount)
        XCTAssertEqual(ready, .ready, "学校公开页的空滑块容器有宽度但没有高度")
        let submitted = await CommunityPortalLogin.submit(in: view, credentials: credentials)
        XCTAssertEqual(submitted, true)
        let clicked = try await view.evaluateJavaScript("document.body.dataset.clicked") as? String
        XCTAssertEqual(clicked, "yes")

        await load(challenge: true)
        let challenge = await CommunityPortalLogin.readiness(in: view, account: credentials.effectiveCASAccount)
        XCTAssertEqual(challenge, .challenge)
        let skipped = await CommunityPortalLogin.submit(in: view, credentials: credentials)
        XCTAssertEqual(skipped, false)
        let password = try await view.evaluateJavaScript("document.getElementById('password').value") as? String
        XCTAssertEqual(password, "")

        await load(action: "https://example.invalid/unexpected")
        let manual = await CommunityPortalLogin.readiness(in: view, account: credentials.effectiveCASAccount)
        XCTAssertEqual(manual, .manual)
    }
}

@MainActor
private final class FixtureNavigation: NSObject, WKNavigationDelegate {
    var ready: XCTestExpectation?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { ready?.fulfill() }
}
