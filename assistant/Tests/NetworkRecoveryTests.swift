import XCTest
import AppIntents
@testable import SZUReservationAssistant

@MainActor
final class NetworkRecoveryTests: XCTestCase {
    func testShortcutDiscoveryAndIsolation() async throws {
        XCTAssertTrue(AppRuntime.isIsolated)
        XCTAssertEqual(AssistantAppShortcuts.appShortcuts.count, 2)
        XCTAssertFalse(AssistantShortcuts.shared.configureHotkey(enabled: true))
        XCTAssertTrue(AssistantShortcuts.shared.configureHotkey(enabled: false))
        let original = SZUAppDelegate.session?.tab
        _ = try await FindCampusSpaceIntent().perform()
        _ = try await ShowTodayReservationsIntent().perform()
        XCTAssertEqual(SZUAppDelegate.session?.tab, original)
    }

    func testOldPathCannotOverrideDisconnectOrLaterRecovery() async {
        var old: CheckedContinuation<ReservationReachability, Never>?
        var attempts = 0
        var recovered = 0
        let monitor = NetworkMonitor {
            attempts += 1
            if attempts == 1 { return await withCheckedContinuation { old = $0 } }
            return ReservationReachability(library: false, ehall: true)
        }
        monitor.onRecovery = { recovered += 1 }
        let initial = Task { await monitor.probeCampusNetwork() }
        while old == nil { await Task.yield() }
        monitor.pathChanged(connected: false)
        XCTAssertEqual(monitor.campusStatus, .offline)
        XCTAssertFalse(monitor.isEhallReachable)
        monitor.pathChanged(connected: true)
        await monitor.probeCampusNetwork()
        XCTAssertEqual(monitor.campusStatus, .offCampusOnly)
        old?.resume(returning: ReservationReachability(library: true, ehall: false))
        await initial.value
        XCTAssertEqual(monitor.campusStatus, .offCampusOnly)
        XCTAssertTrue(monitor.isEhallReachable)
        XCTAssertEqual(attempts, 2)
        await monitor.probeCampusNetwork()
        XCTAssertEqual(recovered, 1)
    }

    func testLibraryProbeRejectsLoginHTMLAndForeignRedirects() throws {
        let endpoint = try XCTUnwrap(URL(string: "http://172.31.3.96:81/ic-web/roomMenu"))
        let data = Data(#"{"code":0,"data":[{"id":1,"name":"测试"}]}"#.utf8)
        XCTAssertTrue(ReservationReachability.validLibraryResponse(data, at: endpoint))
        XCTAssertFalse(ReservationReachability.validLibraryResponse(data, at: endpoint.appendingPathComponent("portal")))
        XCTAssertFalse(ReservationReachability.validLibraryResponse(Data("<html>Sign in</html>".utf8), at: endpoint))
        XCTAssertFalse(ReservationReachability.validLibraryResponse(Data(#"{"code":0}"#.utf8), at: endpoint))
        XCTAssertTrue(ReservationReachability.validLibraryResponse(Data(#"{"code":300}"#.utf8), at: endpoint))
    }

    func testWakeRetriesUnavailableServicesAndDeliversOnlyOnce() async {
        var attempts = 0
        var recovered = 0
        let monitor = NetworkMonitor {
            attempts += 1
            return ReservationReachability(library: attempts >= 2, ehall: false)
        }
        monitor.onRecovery = { recovered += 1 }
        let ready = await monitor.waitForWakeRecovery(retryDelays: [.zero, .zero, .zero])
        XCTAssertTrue(ready)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(monitor.campusStatus, .campusIntranetReachable)
        XCTAssertFalse(monitor.isEhallReachable)
        XCTAssertEqual(recovered, 0)
        monitor.pathChanged(connected: false)
        let timedOut = await monitor.waitForWakeRecovery(retryDelays: [.zero])
        XCTAssertFalse(timedOut)
        monitor.pathChanged(connected: true)
        await monitor.probeCampusNetwork()
        XCTAssertEqual(recovered, 1)
    }

    func testNetworkOnlySkipsBackgroundProbesButAllowsManualCheck() async {
        var attempts = 0
        let monitor = NetworkMonitor {
            attempts += 1
            return ReservationReachability(library: true, ehall: true)
        }
        monitor.backgroundProbesEnabled = false
        monitor.pathChanged(connected: false)
        monitor.pathChanged(connected: true)
        let woke = await monitor.waitForWakeRecovery()
        XCTAssertFalse(woke)
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(monitor.campusStatus, .unknown)
        await monitor.probeCampusNetwork()
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(monitor.isEhallReachable)
    }

    func testSwitchingToNetworkOnlyDiscardsInFlightWake() async {
        var pending: CheckedContinuation<ReservationReachability, Never>?
        let monitor = NetworkMonitor {
            await withCheckedContinuation { pending = $0 }
        }
        let task = Task { await monitor.waitForWakeRecovery() }
        while pending == nil { await Task.yield() }
        monitor.backgroundProbesEnabled = false
        pending?.resume(returning: ReservationReachability(library: true, ehall: true))
        let recovered = await task.value
        XCTAssertFalse(recovered)
        XCTAssertNil(monitor.lastCheckedAt)
        XCTAssertFalse(monitor.isEhallReachable)
    }

    func testOnlyNewCompletedCampusChecksCountTowardWakeTime() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var snapshot = CampusNetworkSnapshot(json: [
            "pid": 101, "network_label": "深大教学区 SRun", "state": "online", "probe_count": 10,
            "updated_at": start.timeIntervalSince1970 - 100, "monitor_interval": 120,
            "next_check_at": start.timeIntervalSince1970 + 20
        ])
        var meter = try XCTUnwrap(CampusWakeMeasurement(at: start, previous: snapshot))
        func observe(_ seconds: TimeInterval) -> CampusWakeMeasurement.Outcome {
            let now = start.addingTimeInterval(seconds)
            snapshot.updatedAt = now
            return meter.observe(snapshot, now: now)
        }
        XCTAssertEqual(observe(1), .pending)
        snapshot.probeCount = 11
        XCTAssertEqual(observe(2), .pending)
        snapshot.nextCheckAt = nil
        XCTAssertEqual(observe(3), .pending)
        snapshot.nextCheckAt = start.addingTimeInterval(128)
        XCTAssertEqual(observe(4), .pending)
        XCTAssertEqual(observe(9), .finished(.online(8)))
        snapshot.state = .authenticating
        XCTAssertEqual(observe(90), .finished(.timeout))
        XCTAssertEqual(observe(3600), .discard)
        snapshot.state = .online
        snapshot.networkLabel = "手机热点"
        XCTAssertEqual(observe(10), .discard)
        snapshot.pid = 200
        XCTAssertEqual(observe(10), .discard)
    }

    func testWakeHistoryIsBoundedAndClearable() throws {
        let name = "tests.network.wake." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var history = CampusWakeHistory(defaults: defaults)
        for duration in 1...20 { history.append(.online(duration)) }
        history.append(.timeout)
        let loaded = CampusWakeHistory(defaults: defaults)
        XCTAssertEqual(loaded.samples.count, 20)
        XCTAssertEqual(loaded.samples.first, .online(2))
        XCTAssertEqual(loaded.samples.last, .timeout)
        XCTAssertTrue(loaded.summary.contains("中位数 11 秒"))
        history.clear()
        XCTAssertTrue(CampusWakeHistory(defaults: defaults).samples.isEmpty)
    }

    func testReportUsesOnlyAllowedFieldsAndValues() {
        let privateText = "secret-abc 192.168.1.1 校园卡号"
        let details: [String: Any] = [
            "verdict": privateText,
            "physical": ["ip_masked": privateText],
            "dns": ["ok": true, "host": privateText] as [String: Any],
            "internet": ["default_route": ["state": "online", "summary": privateText],
                         "physical_direct": ["state": privateText]]
        ]
        let snapshot = CampusNetworkSnapshot(json: [
            "state": "online", "network_label": privateText, "ip": privateText, "detail": privateText,
            "version": privateText, "last_auth_method": privateText, "state_text": privateText
        ])
        let preview = CampusSupportReport.preview(engineVersion: privateText, snapshot: snapshot, history: CampusWakeHistory(),
                                                  diagnostic: CampusSupportReport.diagnosticSummary(details))
        XCTAssertTrue(preview.contains("默认路径  可用"))
        XCTAssertTrue(preview.contains("物理直连  未知"))
        XCTAssertFalse(preview.contains("secret-abc"))
        XCTAssertFalse(preview.contains("192.168"))
        XCTAssertFalse(preview.contains("校园卡号"))
        XCTAssertEqual(CampusSupportReport.safeVersion("1.7.9-szu"), "1.7.9-szu")
    }

    func testNewSettingsKeepPreviousDefaultsAndRoundTrip() throws {
        let name = "tests.network.settings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("旧版", forKey: "settings.backgroundMode")
        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.backgroundMode, .full)
        XCTAssertFalse(settings.requireFullDuration)
        XCTAssertFalse(settings.finderHotkey)
        XCTAssertTrue(settings.showCountdown)
        XCTAssertEqual(settings.reminderLeadMinutes, 15)
        XCTAssertFalse(settings.endReminderEnabled)
        settings.backgroundMode = .energySaving
        settings.requireFullDuration = true
        settings.finderHotkey = true
        settings.showCountdown = false
        settings.reminderLeadMinutes = 30
        settings.endReminderEnabled = true
        let restored = SettingsStore(defaults: defaults)
        XCTAssertEqual(restored.backgroundMode, .energySaving)
        XCTAssertTrue(restored.requireFullDuration)
        XCTAssertTrue(restored.finderHotkey)
        XCTAssertFalse(restored.showCountdown)
        XCTAssertEqual(restored.reminderLeadMinutes, 30)
        XCTAssertTrue(restored.endReminderEnabled)
    }
}
