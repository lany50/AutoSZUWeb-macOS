import AppKit
import XCTest
@testable import SZUReservationAssistant

@MainActor
final class ShuttleMapTests: XCTestCase {
    func testOfficialMapRootAndNavigation() {
        XCTAssertEqual(ShuttleMapOrigin.home.absoluteString, "https://kpeak.szu.edu.cn:8443/")
        XCTAssertTrue(ShuttleMapOrigin.allows(ShuttleMapOrigin.home))
        XCTAssertTrue(ShuttleMapOrigin.allows(URL(string: "https://KPEAK.SZU.EDU.CN:8443/#/routes?line=1")))
        XCTAssertTrue(ShuttleMapOrigin.allows(URL(string: "https://kpeak.szu.edu.cn:8443/map/stops")))
    }

    func testTopLevelNavigationRejectsOtherOriginsAndCredentials() throws {
        XCTAssertFalse(ShuttleMapOrigin.allows(nil))
        for address in [
            "http://kpeak.szu.edu.cn:8443/",
            "https://kpeak.szu.edu.cn/",
            "https://kpeak.szu.edu.cn:8444/",
            "https://authserver.szu.edu.cn:8443/",
            "https://kpeak.szu.edu.cn.example.org:8443/",
            "https://example.org@kpeak.szu.edu.cn:8443/",
            "https://kpeak.szu.edu.cn:8443@example.org/",
            "file:///tmp/example",
            "javascript:void(0)",
            "about:blank"
        ] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertFalse(ShuttleMapOrigin.allows(url), address)
        }
    }

    func testIsolatedMapNeverCreatesAWebView() {
        XCTAssertTrue(AppRuntime.isIsolated)
        let page = ShuttleMapPage()
        let host = NSView(frame: .zero)
        page.attach(to: host)
        page.reload()
        page.back()
        XCTAssertNil(page.webView)
        XCTAssertTrue(host.subviews.isEmpty)
        page.stop(in: host)
    }
}
