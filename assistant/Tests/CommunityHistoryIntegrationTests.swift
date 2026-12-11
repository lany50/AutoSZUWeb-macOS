import XCTest
@testable import SZUReservationAssistant

@MainActor
final class CommunityHistoryIntegrationTests: XCTestCase {
    private func entry(_ id: String = "record-A", status: ReservationRecordStatus = .upcoming) -> MyReservationItem {
        .init(id: id, system: .community, title: "琴房", location: "时光社区", dateText: "2099-01-02",
              timeRange: "14:00-15:00", status: status, officialURL: CommunityPortalDestination.history.url, isMockData: false)
    }

    func testCommunitySessionEndingAfterMidnightStaysUpcomingUntilItsEnd() throws {
        let item = MyReservationItem(id: "midnight", system: .community, title: "琴房", location: "",
            dateText: "2099-01-02", timeRange: "23:30-00:30", status: .active,
            officialURL: CommunityPortalDestination.history.url, isMockData: false)
        let beforeEnd = try XCTUnwrap(NotificationManager.parseStartDate(dateText: "2099-01-03", timeRange: "00:15"))
        let atEnd = try XCTUnwrap(NotificationManager.parseStartDate(dateText: "2099-01-03", timeRange: "00:30"))
        XCTAssertEqual(item.section(at: beforeEnd), .upcoming)
        XCTAssertEqual(item.section(at: atEnd), .history)
    }

    private func next(_ manager: ReservationManager) -> MyReservationItem? {
        // Move the clock beyond the unrelated development samples.
        let now = NotificationManager.parseStartDate(dateText: "2099-01-01", timeRange: "00:00")!
        return MenuBarPopoverView.nextReservation(in: manager.myReservationsState.payload ?? [], now: now)
    }

    private func obsolete(_ existing: [String], _ input: NotificationManager.SyncInput) -> [String] {
        let desired = Set(input.items.compactMap { item -> String? in
            guard !item.isMockData, item.status == .upcoming, input.authoritative.contains(item.system),
                  let owner = input.owners[item.system] else { return nil }
            return NotificationManager.scope(item.system, owner) + item.id
        })
        return NotificationManager.obsoleteIDs(existing: existing, owners: input.owners,
            authoritative: input.authoritative, desired: desired, enabled: input.enabled, muted: input.muted)
    }

    func testChangingPreferencesOfflineCancelsOnlyTheMutedRowAndDefersNewReminders() async throws {
        let env = CommunityHistoryEnvironment()
        defer { env.clean() }
        let profile = try env.match("A"), manager = env.manager()
        let first = entry("one"), second = entry("two")
        let prefix = NotificationManager.scope(.community, profile.owner)
        let existing = [prefix + first.id, prefix + second.id]
        manager.fetchCommunityHistory = { _, _ in [first, second] }
        await manager.refreshMyReservations()
        manager.fetchCommunityHistory = { _, _ in throw CommunityHistoryService.Failure.unavailable }
        await manager.refreshMyReservations()

        await manager.setItemReminder(false, for: first)
        var sync = try XCTUnwrap(env.lastSync)
        XCTAssertFalse(sync.authoritative.contains(.community))
        XCTAssertEqual(obsolete(existing, sync), [existing[0]])
        XCTAssertFalse(manager.reminderEnabled(for: first))

        await manager.setItemReminder(true, for: first)
        sync = try XCTUnwrap(env.lastSync)
        XCTAssertFalse(sync.authoritative.contains(.community), "Unmuting an offline row must not install a new notification")
        XCTAssertEqual(obsolete([existing[1]], sync), [])
        XCTAssertTrue(manager.reminderEnabled(for: first))
        await manager.setRemindersEnabled(false)
        XCTAssertEqual(obsolete(existing, try XCTUnwrap(env.lastSync)), existing)
        await manager.setRemindersEnabled(true)
        XCTAssertFalse(try XCTUnwrap(env.lastSync).authoritative.contains(.community))

        // School confirms only the second booking. The old cache cannot bring the first one back.
        manager.fetchCommunityHistory = { _, _ in [second] }
        await manager.refreshMyReservations()
        sync = try XCTUnwrap(env.lastSync)
        XCTAssertTrue(sync.authoritative.contains(.community))
        XCTAssertEqual(sync.items.filter { $0.system == .community }, [second])
        XCTAssertEqual(obsolete(existing, sync), [existing[0]])
    }

    func testConfirmedCommunityRecordAppearsInMenuAndListAndCancellationRemovesReminder() async throws {
        let env = CommunityHistoryEnvironment()
        defer { env.clean() }
        let profile = try env.match("A")
        let manager = env.manager()
        let rows = [entry()]
        manager.fetchCommunityHistory = { id, accounts in
            XCTAssertEqual(id, profile.id)
            XCTAssertEqual(accounts, ["card-A", "student-A"])
            return rows
        }
        await manager.refreshMyReservations()
        let item = entry(), reminder = NotificationManager.scope(.community, profile.owner) + item.id
        XCTAssertTrue(manager.myReservationsState.payload?.contains(item) == true)
        XCTAssertEqual(next(manager)?.rowID, item.rowID)
        XCTAssertTrue(manager.reminderEnabled(for: item))
        XCTAssertEqual(obsolete([reminder], try XCTUnwrap(env.lastSync)), [])
        let cancelled = entry(status: .cancelled)
        manager.fetchCommunityHistory = { _, _ in [cancelled] }
        await manager.refreshMyReservations()
        XCTAssertEqual(manager.myReservationsState.payload?.first(where: { $0.id == item.id })?.section(at: Date()), .history)
        XCTAssertNil(next(manager))
        XCTAssertEqual(obsolete([reminder], try XCTUnwrap(env.lastSync)), [reminder])
    }

    func testTransientCommunityFailurePreservesOwnDiskCacheAndReminderWithoutStalingSports() async throws {
        let env = CommunityHistoryEnvironment()
        defer { env.clean() }
        let profile = try env.match("A"), confirmed = entry()
        let first = env.manager()
        first.fetchCommunityHistory = { _, _ in [confirmed] }
        await first.refreshMyReservations()
        let restarted = env.manager()
        restarted.fetchCommunityHistory = { _, _ in throw URLError(.timedOut) }
        await restarted.refreshMyReservations()
        XCTAssertTrue(restarted.myReservationsState.payload?.contains(confirmed) == true)
        XCTAssertTrue(restarted.staleReservationSources.contains(.community))
        XCTAssertFalse(restarted.staleReservationSources.contains(.sports))
        XCTAssertEqual(restarted.sportsPaymentSummary, "1 笔待处理")
        let reminder = NotificationManager.scope(.community, profile.owner) + confirmed.id
        let sync = try XCTUnwrap(env.lastSync)
        XCTAssertFalse(sync.authoritative.contains(.community))
        XCTAssertTrue(sync.authoritative.contains(.sports))
        XCTAssertEqual(obsolete([reminder], sync), [])
    }

    func testSchoolLogoutAndWrongAccountRemoveMemoryDiskCacheAndExistingReminders() async throws {
        for failure in [CommunityHistoryService.Failure.signedOut, .differentAccount] {
            let env = CommunityHistoryEnvironment()
            defer { env.clean() }
            let profile = try env.match("A"), confirmed = entry()
            let manager = env.manager()
            manager.fetchCommunityHistory = { _, _ in [confirmed] }
            await manager.refreshMyReservations()
            manager.fetchCommunityHistory = { _, _ in throw failure }
            await manager.refreshMyReservations()
            XCTAssertFalse(manager.myReservationsState.payload?.contains(confirmed) == true)
            let reminder = NotificationManager.scope(.community, profile.owner) + confirmed.id
            let sync = try XCTUnwrap(env.lastSync)
            XCTAssertTrue(sync.authoritative.contains(.community))
            XCTAssertEqual(obsolete([reminder], sync), [reminder])
            let restarted = env.manager()
            restarted.fetchCommunityHistory = { _, _ in throw URLError(.notConnectedToInternet) }
            await restarted.refreshMyReservations()
            XCTAssertFalse(restarted.myReservationsState.payload?.contains(confirmed) == true,
                           "A later offline launch must not restore the rejected identity's cached record")
        }
    }

    func testAccountChangeDuringSchoolReadDoesNotPublishOldRowsOrKeepOldReminder() async throws {
        let env = CommunityHistoryEnvironment()
        defer { env.clean() }
        let a = try env.match("A"), first = entry(), second = entry("record-B")
        let manager = env.manager()
        manager.fetchCommunityHistory = { _, _ in [first] }
        await manager.refreshMyReservations()
        let reminder = NotificationManager.scope(.community, a.owner) + first.id
        var oldResponseReturned = false, fetchedB = false
        manager.fetchCommunityHistory = { id, accounts in
            if id == a.id {
                // The old request succeeds after the active school profile has changed.
                _ = try env.match("B")
                oldResponseReturned = true
                return [first]
            }
            XCTAssertEqual(accounts, ["card-B", "student-B"])
            fetchedB = true
            return [second]
        }
        await manager.refreshMyReservations()
        XCTAssertTrue(oldResponseReturned && fetchedB)
        XCTAssertTrue(manager.myReservationsState.payload?.contains(second) == true)
        XCTAssertFalse(manager.myReservationsState.payload?.contains(first) == true)
        XCTAssertEqual(next(manager)?.rowID, second.rowID)
        XCTAssertEqual(obsolete([reminder], try XCTUnwrap(env.lastSync)), [reminder])
    }
}

@MainActor
private final class CommunityHistoryEnvironment {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "test.community.integration.\(UUID())"
    let defaults: UserDefaults
    let auth: AuthenticationManager
    var lastSync: NotificationManager.SyncInput?

    init() {
        defaults = UserDefaults(suiteName: suite)!
        auth = AuthenticationManager(localStore: LocalSecretStore(directory: folder, namespace: "fixture"), defaults: defaults)
    }

    func match(_ account: String) throws -> (id: UUID, accounts: [String], owner: String) {
        let credentials = StoredCampusCredentials(campusCardNumber: "card-\(account)", studentId: "student-\(account)", password: "test-only")
        // This test never creates or removes a real WebKit store.
        defaults.removeObject(forKey: CommunityPortalLogin.profileKey)
        try auth.saveCredentials(credentials)
        defaults.set(try XCTUnwrap(CommunityPortalLogin.owner(credentials)), forKey: CommunityPortalLogin.ownerKey)
        defaults.set(UUID().uuidString, forKey: CommunityPortalLogin.profileKey)
        defaults.set(true, forKey: CommunityPortalLogin.historyEnabledKey)
        return try XCTUnwrap(auth.communityHistoryProfile)
    }

    func manager() -> ReservationManager {
        let notifications = NotificationManager(defaults: defaults)
        notifications.observeSync = { [weak self] in self?.lastSync = $0 }
        return .init(libraryProvider: MockLibraryProvider(), sportsProvider: MockSportsProvider(), settings: SettingsStore(defaults: defaults),
            networkMonitor: NetworkMonitor(), authManager: auth, cacheManager: CacheManager(directoryURL: folder), notificationManager: notifications)
    }

    func clean() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
}
