import XCTest
@testable import SZUReservationAssistant

@MainActor
final class CampusNetworkAuthTests: XCTestCase {
    func testPortalAcknowledgementIsNotInternetRecovery() {
        let online = #"{"ok":true,"data":{"authenticated":true,"already_online":true,"internet_verified":false}}"#
        let accepted = #"{"ok":true,"data":{"authenticated":true,"already_online":false,"internet_verified":false}}"#
        XCTAssertEqual(CampusNetworkController.manualAuthMessage(status: 0, output: online),
                       "门户显示已在线，尚未确认外网连通。可运行一键诊断。")
        XCTAssertEqual(CampusNetworkController.manualAuthMessage(status: 0, output: accepted),
                       "门户已接受认证，尚未确认外网连通。可运行一键诊断。")
    }

    func testOnlyVerifiedResultClaimsInternetAccess() {
        let verified = #"{"ok":true,"data":{"authenticated":true,"already_online":true,"internet_verified":true}}"#
        let pending = #"{"ok":true,"data":{"authenticated":true,"dormitory_verification_pending":true,"internet_verified":false}}"#
        XCTAssertEqual(CampusNetworkController.manualAuthMessage(status: 0, output: verified),
                       "外网复查通过，当前可以上网。")
        XCTAssertEqual(CampusNetworkController.manualAuthMessage(status: 0, output: pending),
                       "宿舍网连接尚未确认恢复，可运行一键诊断。")
        XCTAssertFalse(CampusNetworkController.manualAuthMessage(status: 124, output: verified).contains("可以上网"))
    }

    func testOlderOrMalformedOutputDoesNotClaimRecovery() {
        let legacy = #"{"ok":true,"data":{"authenticated":true,"already_online":true,"default_route":"HTTP 204"}}"#
        XCTAssertTrue(CampusNetworkController.manualAuthMessage(status: 0, output: legacy).contains("尚未确认外网连通"))
        XCTAssertTrue(CampusNetworkController.manualAuthMessage(status: 0, output: "").contains("结果无法确认"))
    }

    func testCLIErrorSurvivesAndBusyIsDistinguished() {
        let failed = #"{"ok":false,"error":{"code":"auth_failed","message":"E2901：认证服务拒绝请求"}}"#
        let unverified = #"{"ok":false,"error":{"code":"connectivity_unverified","message":"门户报告已在线，外网复查未通过"}}"#
        XCTAssertEqual(CampusNetworkController.manualAuthMessage(status: 1, output: failed),
                       "E2901：认证服务拒绝请求")
        XCTAssertEqual(CampusNetworkController.manualAuthMessage(status: 1, output: unverified),
                       "门户报告已在线，外网复查未通过")
        XCTAssertEqual(CampusNetworkController.manualAuthMessage(status: 75, output: ""),
                       "已有一轮认证在进行中，请稍候")
    }
}
