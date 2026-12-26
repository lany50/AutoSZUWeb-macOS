import XCTest
@testable import SZUReservationAssistant

@MainActor
final class CampusNetworkAuthTests: XCTestCase {
    func testExternalNetworkDoesNotImplyCampusLogin() {
        var sample = CampusNetworkSnapshot(json: ["state": "online", "network_label": "其他或未确认网络"])
        XCTAssertEqual(sample.connectionTitle, "未识别到校园网")
        XCTAssertEqual(sample.summary, "当前网络可上网，校园网自动认证待命")
        sample.networkLabel = "深大宿舍区 ePortal"
        XCTAssertEqual(sample.connectionTitle, "宿舍区 · 可上网")
    }

    func testSystemCheckNeverMasksCredentialOrStaleState() {
        var sample = CampusNetworkSnapshot(json: ["state": "attention", "ip": "192.0.2.1",
            "check_system_path": true, "updated_at": 1.0])
        XCTAssertTrue(sample.needsSystemCheck)
        sample.networkLabel = "深大教学区 SRun"
        XCTAssertEqual(sample.forDisplay(systemOnline: true).connectionTitle, "教学区 · 可上网")
        XCTAssertEqual(sample.forDisplay(systemOnline: false).state, .attention)
        XCTAssertEqual(sample.state, .attention)
        XCTAssertFalse(sample.displaySnapshot(at: Date()).needsSystemCheck)
        sample.state = .paused
        XCTAssertFalse(sample.needsSystemCheck)
        sample.state = .waiting
        XCTAssertTrue(sample.needsSystemCheck)
        sample.networkLabel = "其他或未确认网络"
        XCTAssertEqual(sample.forDisplay(systemOnline: true).connectionTitle, "未识别到校园网")
        sample.retryBlocked = true
        XCTAssertEqual(sample.forDisplay(systemOnline: true).state, .waiting)
        XCTAssertFalse(sample.needsSystemCheck)
    }

    func testLocalComparisonOnlyUsesFullCampusCardAndPreservesExactPassword() {
        func input(_ card: String, _ password: String) -> String? {
            CampusPasswordComparison.input(for: .init(campusCardNumber: card, studentId: "99990000", password: password))
        }
        XCTAssertEqual(input(" 012345 ", " p@ss+&=%中文 "), "012345\n p@ss+&=%中文 \n")
        XCTAssertNil(input("", "fixture"), "never use the student ID in place of the card")
        XCTAssertNil(input("not-addressable", "fixture"))
        XCTAssertNil(input("123456", ""))
        for bad in ["one\ntwo", "one\rtwo", "a\u{0}b", String(repeating: "密", count: 171)] {
            XCTAssertNil(input("123456", bad))
        }
    }

    func testCampusSyncAcceptsOnlyMatchingStructuredResults() {
        func response(_ text: String, _ apply: Bool, status: Int32 = 0) -> CampusPasswordComparison {
            CampusPasswordComparison.parse(status: status,
                output: #"{"ok":true,"data":{"comparison":"\#(text)"}}"#, applying: apply)
        }
        XCTAssertEqual(response("differs", false), .differs)
        XCTAssertEqual(response("matches", false), .matches)
        XCTAssertEqual(response("different_card", false), .differentCard)
        XCTAssertEqual(response("updated", true), .updated)
        XCTAssertEqual(response("matches", true), .matches)
        XCTAssertEqual(response("different_card", true), .differentCard)
        XCTAssertEqual(response("updated", false), .unavailable)
        XCTAssertEqual(response("differs", true), .unavailable)
        XCTAssertEqual(response("updated", true, status: 75), .unavailable)
        XCTAssertEqual(response("unknown", false), .unavailable)
        XCTAssertEqual(CampusPasswordComparison.parse(status: 0, output: "invalid", applying: true), .unavailable)
        XCTAssertEqual(CampusPasswordComparison.parse(status: 0, output:
            #"{"ok":false,"data":{"comparison":"updated"}}"#, applying: true), .unavailable)
    }

    func testFreshCampusRecordInvalidatesOpenComparisonEvenForSameCard() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "campus-compare-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let auth = AuthenticationManager(localStore: LocalSecretStore(directory: directory), defaults: defaults)
        let first = auth.credentialRevision
        try auth.saveCredentials(.init(campusCardNumber: "123456", studentId: "", password: "first"))
        let second = auth.credentialRevision
        try auth.saveCredentials(.init(campusCardNumber: "123456", studentId: "", password: "second"))
        let third = auth.credentialRevision
        auth.clearCredentials()
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(second, third)
        XCTAssertNotEqual(third, auth.credentialRevision)
    }

    func testHandsetConnectivityDoesNotHideBlockedAutomaticLogin() {
        var sample = CampusNetworkSnapshot(json: ["state": "online", "retry_blocked": true, "auto_auth": true,
             "last_auth_time": "2026-12-12 21:39:17", "retry_text": "宿舍自动登录已暂停"])
        XCTAssertTrue(sample.state.isOnline)
        XCTAssertEqual(sample.automaticLoginWarning, "宿舍自动登录已暂停")
        sample.autoAuth = false
        XCTAssertNil(sample.automaticLoginWarning)
        sample.autoAuth = true
        sample.retryBlocked = false
        XCTAssertNil(sample.automaticLoginWarning)
        XCTAssertNil(CampusNetworkSnapshot(json: ["retry_text": "外网已可用"]).automaticLoginWarning)
    }

    func testCountdownUsesTheVisibleCardClockAndNinetySecondTimeout() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var sample = CampusNetworkSnapshot()
        sample.state = .online
        sample.networkLabel = "深大教学区 SRun"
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
                       "已有连接可用，本次检查未验证保存的密码。")
        let newLogin = #"{"ok":true,"data":{"authenticated":true,"already_online":false,"internet_verified":true}}"#
        XCTAssertEqual(CampusNetworkController.manualAuthMessage(status: 0, output: newLogin),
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

    func testOnlyANewerCampusCheckClearsPendingManualConnectivity() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let waiting = #"{"ok":false,"error":{"code":"connectivity_unverified","message":"外网尚未通过"}}"#
        let check = CampusNetworkController.manualCheck(status: 1, output: waiting, completedAt: now)
        var sample = CampusNetworkSnapshot()
        sample.state = .online
        sample.networkLabel = "深大教学区 SRun"
        sample.updatedAt = now.addingTimeInterval(12)
        sample.networkLabel = "深大教学区 SRun"
        sample.monitorInterval = 30
        sample.nextCheckAt = now.addingTimeInterval(30)
        XCTAssertFalse(check.isSuperseded(by: sample, at: now.addingTimeInterval(12)),
                       "A newer heartbeat alone does not establish another network check")
        sample.nextCheckAt = now.addingTimeInterval(40)
        XCTAssertFalse(check.isSuperseded(by: sample, at: now.addingTimeInterval(12)),
                       "A newer scheduled check, proxy connectivity and portal label do not attest the physical path")
        sample.campusVerifiedAt = now
        XCTAssertFalse(check.isSuperseded(by: sample, at: now.addingTimeInterval(12)), "not newer than manual result")
        sample.campusVerifiedAt = now.addingTimeInterval(13)
        XCTAssertFalse(check.isSuperseded(by: sample, at: now.addingTimeInterval(15)), "verification after snapshot")
        sample.campusVerifiedAt = now.addingTimeInterval(10)
        for network in ["", "其他或未确认网络", "手机热点"] {
            sample.networkLabel = network
            XCTAssertFalse(check.isSuperseded(by: sample, at: now.addingTimeInterval(12)))
        }
        for network in ["深大教学区 SRun", "深大宿舍区 ePortal"] {
            sample.networkLabel = network
            XCTAssertTrue(check.isSuperseded(by: sample, at: now.addingTimeInterval(12)))
        }
        XCTAssertFalse(check.isSuperseded(by: sample, at: now.addingTimeInterval(120)), "expired snapshot")
        sample.state = .attention
        XCTAssertFalse(check.isSuperseded(by: sample, at: now.addingTimeInterval(12)))
    }

    func testCredentialsAndAmbiguousManualErrorsRemainInDatedHistory() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let online = CampusNetworkSnapshot(json: ["state": "online", "network_label": "深大教学区 SRun",
            "updated_at": now.timeIntervalSince1970 + 12, "campus_verified_at": now.timeIntervalSince1970 + 10])
        XCTAssertEqual(online.campusVerifiedAt, now.addingTimeInterval(10))
        XCTAssertNil(CampusNetworkSnapshot(json: ["campus_verified_at": 0.0]).campusVerifiedAt)
        XCTAssertNil(CampusNetworkSnapshot(json: ["campus_verified_at": -1.0]).campusVerifiedAt)
        for output in [
            #"{"ok":false,"error":{"code":"auth_failed","message":"E2901 认证服务拒绝"}}"#,
            #"{"ok":false,"error":{"code":"credentials_unavailable","message":"账号不可用"}}"#,
            "无法读取本次结果"
        ] {
            let check = CampusNetworkController.manualCheck(status: 1, output: output, completedAt: now)
            XCTAssertFalse(check.awaitingConnectivity)
            XCTAssertFalse(check.isSuperseded(by: online, at: now.addingTimeInterval(12)))
            XCTAssertEqual(check.completedAt, now)
            XCTAssertFalse(check.message.isEmpty)
        }
        let result = #"{"ok":true,"data":{"authenticated":true,"already_online":true,"internet_verified":false}}"#
        XCTAssertTrue(CampusNetworkController.manualCheck(status: 0, output: result, completedAt: now).awaitingConnectivity)
        let legacy = #"{"ok":true,"data":{"authenticated":true,"already_online":true}}"#
        XCTAssertFalse(CampusNetworkController.manualCheck(status: 0, output: legacy, completedAt: now).awaitingConnectivity)
    }
}
