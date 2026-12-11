import XCTest
@testable import SZUReservationAssistant

@MainActor
final class CampusNetworkAuthTests: XCTestCase {
    func testCountdownUsesTheVisibleCardClockAndNinetySecondTimeout() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var sample = CampusNetworkSnapshot()
        sample.state = .online
        sample.updatedAt = now
        sample.nextCheckAt = now.addingTimeInterval(45)
        XCTAssertEqual(sample.summary(at: now.addingTimeInterval(30)), "外网可用 · 15 秒后复查")
        XCTAssertEqual(sample.summary(at: now.addingTimeInterval(45)), "外网可用 · 等待复查结果")
        XCTAssertFalse(sample.isStale(at: now.addingTimeInterval(89)))
        XCTAssertEqual(sample.displaySnapshot(at: now.addingTimeInterval(90)).state, .attention)
    }

    func testUnchangedHeartbeatExpiresWithoutRereadAndAtomicReplacementRecovers() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func publish(pid: Int, at time: Date) throws {
            let payload: [String: Any] = ["pid": pid, "updated_at": time.timeIntervalSince1970, "state": "online"]
            try JSONSerialization.data(withJSONObject: payload).write(to: file, options: .atomic)
        }
        var reads = 0
        var reader = CampusHeartbeatReader()
        var sample = CampusNetworkSnapshot()
        func poll(_ pid: Int32, _ offset: TimeInterval) {
            sample = reader.poll(file, residentPID: pid, previous: sample, now: now.addingTimeInterval(offset)) {
                reads += 1
                return try Data(contentsOf: $0)
            }
        }
        try publish(pid: 101, at: now)
        poll(101, 0); poll(101, 30); poll(101, 89)
        XCTAssertEqual(sample.state, .online)
        poll(101, 90)
        XCTAssertEqual(sample.state, .attention)
        XCTAssertEqual(reads, 1)
        try publish(pid: 101, at: now.addingTimeInterval(91))
        poll(101, 91)
        XCTAssertEqual(sample.state, .online)
        XCTAssertEqual(reads, 2)
        // A restarted resident must not inherit an earlier process's recently published status.
        poll(202, 92)
        XCTAssertNil(sample.pid)
        XCTAssertEqual(sample.state, .unknown)
        try publish(pid: 202, at: now.addingTimeInterval(93))
        poll(202, 93)
        XCTAssertEqual(sample.pid, 202)
        XCTAssertEqual(sample.state, .online)
        try Data("{".utf8).write(to: file, options: .atomic)
        poll(202, 94)
        let afterMalformed = reads
        poll(202, 183)
        XCTAssertEqual(sample.state, .attention)
        XCTAssertEqual(afterMalformed, reads)
        try FileManager.default.removeItem(at: file)
        poll(202, 184)
        XCTAssertEqual(sample.state, .attention)
        try publish(pid: 202, at: now.addingTimeInterval(185))
        poll(202, 185)
        XCTAssertEqual(sample.state, .online)
    }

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
