import XCTest
import UserNotifications
@testable import SZUReservationAssistant

@MainActor
final class ShuttleAlertsTests: XCTestCase {
    func testImmediateAlertOnlyCarriesItsOwnWatchID() {
        let alert = ShuttleAlerts.request(id: "watch-A", title: "荔园小巴", body: "小巴即将到站")
        let other = ShuttleAlerts.request(id: "watch-B", title: "荔园小巴", body: "小巴即将到站")
        XCTAssertEqual(alert.identifier, "szu.shuttle.watch-A")
        XCTAssertNotEqual(alert.identifier, other.identifier)
        XCTAssertEqual(alert.content.title, "荔园小巴")
        XCTAssertEqual(alert.content.body, "小巴即将到站")
        XCTAssertEqual(alert.content.sound, .default)
        XCTAssertNil(alert.trigger)
        XCTAssertEqual(alert.content.userInfo.count, 1)
        XCTAssertEqual(alert.content.userInfo["shuttleID"] as? String, "watch-A")
    }

    func testIsolatedHostCannotAuthorizeSendOrCancelSystemNotifications() async throws {
        guard AppRuntime.isIsolated else { return XCTFail("Expected an isolated test host") }
        let allowed = await ShuttleAlerts.authorize()
        XCTAssertFalse(allowed)
        do {
            try await ShuttleAlerts.send(id: "fixture", title: "离线测试", body: "不可实际发送")
            XCTFail("An isolated test host must not report a successful send")
        } catch ShuttleAlerts.Failure.unavailable {}
        ShuttleAlerts.cancel(id: "fixture")
    }
}
