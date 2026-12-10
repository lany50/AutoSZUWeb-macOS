import XCTest
@testable import SZUReservationAssistant

final class AvailabilityWorkflowTests: XCTestCase {
    func testFiltersClipSpanningPeriodAndRejectTooShortRemainder() throws {
        let long = LibraryTimeSlot(id: "long", startTime: "08:00", endTime: "21:00", status: .available)
        let short = LibraryTimeSlot(id: "short", startTime: "17:45", endTime: "18:15", status: .available)
        let full = LibraryTimeSlot(id: "full", startTime: "18:00", endTime: "20:00", status: .reserved)
        func cabin(_ id: String, _ capacity: LibraryCapacityGroup) -> LibraryCabin {
            LibraryCabin(id: id, name: id, floor: "3F", categoryId: 2, categoryName: "静音舱",
                         campus: .yuehai, spaceType: .silentPod, capacityGroup: capacity, slots: [long, short, full])
        }
        let snapshot = LibraryScheduleSnapshot(campus: .yuehai, date: Date(), categories: [], cabins: [cabin("1", .double), cabin("2", .single)], isMockData: true)
        let rows = LibraryBookingSelection.results(in: snapshot, category: 2, capacity: .single, period: .evening, onlyAvailable: true)
        XCTAssertEqual(rows.map(\.cabin.id), ["2"])
        XCTAssertEqual(rows.map(\.slot.rangeText), ["18:00-21:00"])
        XCTAssertEqual(LibraryTimePickerHelper.defaultEnd(for: "18:00", in: try XCTUnwrap(rows.first).slot, requested: 45), "18:45")
        XCTAssertTrue(LibraryTimePickerHelper.endOptions(for: "18:00", in: rows[0].slot, requested: 45).contains("18:45"))
        let all = LibraryBookingSelection.results(in: snapshot, category: 2, capacity: .single, period: .evening, onlyAvailable: false)
        XCTAssertEqual(all.map(\.slot.status), [.available, .unavailable, .reserved])
    }

    @MainActor
    func testLegacyOneTapPreferenceRequiresNewOptIn() {
        let key = "test.booking-migration.\(UUID())"
        let defaults = UserDefaults(suiteName: key)!
        defer { defaults.removePersistentDomain(forName: key) }
        defaults.set(true, forKey: "settings.oneTapBookingEnabled")
        XCTAssertFalse(SettingsStore(defaults: defaults).oneTapBookingEnabled)
        let settings = SettingsStore(defaults: defaults)
        settings.oneTapBookingEnabled = true
        XCTAssertTrue(SettingsStore(defaults: defaults).oneTapBookingEnabled)
    }

    @MainActor
    func testSlowPreviousQueryCannotReplaceCampusOrEnableStaleSubmission() async throws {
        let provider = HeldLibraryProvider()
        let ns = "test.booking-concurrency.\(UUID())"
        let defaults = UserDefaults(suiteName: ns)!
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(ns)
        defer { defaults.removePersistentDomain(forName: ns); try? FileManager.default.removeItem(at: temp) }
        let manager = ReservationManager(libraryProvider: provider, sportsProvider: MockSportsProvider(),
            settings: SettingsStore(defaults: defaults), networkMonitor: NetworkMonitor(),
            authManager: AuthenticationManager(localStore: LocalSecretStore(directory: temp), defaults: defaults), cacheManager: CacheManager(directoryURL: temp))
        let old = Task { await manager.refreshLibrary() }
        await provider.waitForOldQuery()
        manager.selectedLibraryCampus = .lihu
        XCTAssertFalse(manager.libraryCanSubmit)
        await manager.refreshLibrary()
        XCTAssertEqual(manager.libraryState.payload?.campus, .lihu)
        await provider.releaseOldQuery()
        await old.value
        XCTAssertEqual(manager.libraryState.payload?.campus, .lihu)
        XCTAssertTrue(manager.libraryCanSubmit)
        manager.evaluateStaleness(now: Date().addingTimeInterval(3600))
        XCTAssertFalse(manager.libraryCanSubmit)
        do {
            _ = try await manager.submitLibraryBooking(.init(devId: 1, cabinName: "舱", floor: "3F",
                date: manager.selectedLibraryDate, startTime: "18:00", endTime: "19:00"))
            XCTFail("Expired results must be read-only")
        } catch {}
        let count = await provider.submissions
        XCTAssertEqual(count, 0)
    }
    @MainActor
    func testBrowsingStateSurvivesSidebarNavigationAndViewRecreation() async throws {
        let ns = "test.browsing-history.\(UUID())"
        let defaults = UserDefaults(suiteName: ns)!
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(ns)
        defer { defaults.removePersistentDomain(forName: ns); try? FileManager.default.removeItem(at: temp) }
        let manager = ReservationManager(libraryProvider: MockLibraryProvider(), sportsProvider: MockSportsProvider(),
            settings: SettingsStore(defaults: defaults), networkMonitor: NetworkMonitor(),
            authManager: AuthenticationManager(localStore: LocalSecretStore(directory: temp), defaults: defaults), cacheManager: CacheManager(directoryURL: temp))
        await manager.refreshLibrary()
        let session = AssistantSession(manager: manager, defaults: defaults, network: .isolated())
        manager.libraryBrowsing.period = .evening
        manager.libraryBrowsing.capacity = .single
        manager.libraryBrowsing.onlyAvailable = false
        manager.libraryBrowsing.expanded = true
        let rows = LibraryBookingSelection.results(in: try XCTUnwrap(manager.libraryState.payload), category: nil,
            capacity: manager.libraryBrowsing.capacity, period: manager.libraryBrowsing.period, onlyAvailable: manager.libraryBrowsing.onlyAvailable)
        let row = try XCTUnwrap(rows.first { $0.slot.status == .available })
        manager.libraryBrowsing.selectedID = row.id
        manager.libraryBrowsing.draft = .init(selectionID: row.id, start: row.slot.startTime, end: row.slot.endTime)
        session.tab = .sports
        manager.sportsBrowsing.onlyAvailable = false
        manager.sportsBrowsing.showBalances = true
        session.tab = .library
        let recreated = LibraryTabView(manager: session.manager, onOpenPortal: { _ in }, onRequestLibraryLogin: {})
        XCTAssertEqual(recreated.manager.libraryBrowsing.selectedID, row.id)
        XCTAssertEqual(recreated.manager.libraryBrowsing.draft?.end, row.slot.endTime)
        XCTAssertEqual(recreated.manager.libraryBrowsing.period, .evening)
        XCTAssertEqual(recreated.manager.libraryBrowsing.capacity, .single)
        XCTAssertTrue(recreated.manager.libraryBrowsing.expanded)
        XCTAssertFalse(recreated.manager.libraryBrowsing.onlyAvailable)
        XCTAssertTrue(session.manager.sportsBrowsing.showBalances)
    }

    @MainActor
    func testSportsRapidDateChangeAndOfflineCacheRemainReadOnly() async throws {
        let ns = "test.sports-filter.\(UUID())"
        let defaults = UserDefaults(suiteName: ns)!
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(ns)
        defer { defaults.removePersistentDomain(forName: ns); try? FileManager.default.removeItem(at: temp) }
        let settings = SettingsStore(defaults: defaults)
        let provider = MockSportsProvider { await MainActor.run { settings.sportsSimulation } }
        let manager = ReservationManager(libraryProvider: MockLibraryProvider(), sportsProvider: provider, settings: settings,
            networkMonitor: NetworkMonitor(), authManager: AuthenticationManager(localStore: LocalSecretStore(directory: temp), defaults: defaults),
            cacheManager: CacheManager(directoryURL: temp))
        let original = manager.selectedSportsDate
        let first = Task { await manager.refreshSports() }
        while !manager.isRefreshingSports { await Task.yield() }
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: original)!
        manager.selectedSportsDate = tomorrow
        await manager.refreshSports(); await first.value
        XCTAssertEqual(manager.sportsState.payload?.date, tomorrow)
        XCTAssertTrue(manager.sportsCanSubmit)
        let slot = try XCTUnwrap(manager.sportsState.payload?.slots.first)
        settings.sportsSimulation = .campusNetworkRequired
        await manager.refreshSports()
        XCTAssertNotNil(manager.sportsState.payload)
        XCTAssertFalse(manager.sportsCanSubmit)
        do { _ = try await manager.submitSportsBooking(slot: slot); XCTFail("Cached courts are read-only") }
        catch {}
        manager.selectedSportsDate = original
        await manager.refreshSports()
        XCTAssertNil(manager.sportsState.payload, "Never show tomorrow's cached courts under today's filter")
    }

}

private actor HeldLibraryProvider: LibraryProviderProtocol {
    nonisolated let sourceKind = DataSourceKind.mock(label: "测试")
    private var arrived = false
    private var started: CheckedContinuation<Void, Never>?
    private var finish: CheckedContinuation<Void, Never>?
    private(set) var submissions = 0
    func waitForOldQuery() async {
        if !arrived { await withCheckedContinuation { started = $0 } }
    }
    func releaseOldQuery() { finish?.resume(); finish = nil }
    func fetchSchedule(campus: Campus, date: Date, categoryId: Int?) async throws -> LibraryScheduleSnapshot {
        if campus == .yuehai {
            await withCheckedContinuation { continuation in
                finish = continuation
                arrived = true
                started?.resume(); started = nil
            }
        }
        return LibraryScheduleSnapshot(campus: campus, date: date, categories: [], cabins: [], isMockData: true)
    }
    func fetchMyReservations() async throws -> [MyReservationItem] { [] }
    func submitReservation(_ request: LibraryBookingRequest) async throws -> BookingSubmitResult {
        submissions += 1; return .init(message: "测试")
    }
}
