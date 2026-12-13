import XCTest
@testable import SZUReservationAssistant

private actor LostReceiptSports: SportsProviderProtocol {
    nonisolated let sourceKind = DataSourceKind.mock(label: "回执测试")
    private(set) var posts = 0
    private(set) var reads = 0
    private var records: [MyReservationItem] = []
    private var reject = false
    func setRecords(_ records: [MyReservationItem]) { self.records = records }
    func rejectExplicitly() { reject = true }
    enum Boundary: CaseIterable { case submission, schedule, history }
    private var holdAt: Boundary?
    private var gate: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private var returnsReceipt = false
    func succeedHolding(at boundary: Boundary) { returnsReceipt = true; holdAt = boundary }
    func waitForHold() async {
        if gate == nil { await withCheckedContinuation { observer = $0 } }
    }
    func release() { gate?.resume(); gate = nil }
    private func pause(at boundary: Boundary) async {
        guard holdAt == boundary else { return }
        holdAt = nil
        await withCheckedContinuation { continuation in
            gate = continuation
            observer?.resume(); observer = nil
        }
    }

    func fetchSchedule(campus: Campus, date: Date, sportType: String?, bookingMode: SportsBookingMode,
                       selectedTimeRange: String?) async throws -> SportsScheduleSnapshot {
        await pause(at: .schedule)
        let slot = SportsVenueSlot(id: "court", campus: campus, sportType: "羽毛球", venueName: "测试馆",
            courtNumber: "1号场", bookingMode: bookingMode, dateText: SZUDateFormatting.ymdString(from: date),
            timeRange: "14:00-15:00", status: .available, priceText: nil, courtWID: "court-id")
        return .init(campus: campus, date: date, sportTypes: [slot.sportType], activeSportType: slot.sportType,
            effectiveMode: bookingMode, selectedTimeRange: slot.timeRange, venues: [slot.venueName], slots: [slot], isMockData: true)
    }
    func submitReservation(slot: SportsVenueSlot) async throws -> BookingSubmitResult {
        posts += 1
        await pause(at: .submission)
        if returnsReceipt { return .init(message: "A 的订单", requiresPayment: true, sportsOrderWID: "order-for-A") }
        if reject { throw ProviderError.serverError(code: "1", message: "这个场地已被占用") }
        throw BookingReceiptError.missing
    }
    func fetchMyReservations() async throws -> [MyReservationItem] { await pause(at: .history); reads += 1; return records }
}

private struct ResolvingLibraryAccount: LibraryProviderProtocol {
    let sourceKind = DataSourceKind.mock(label: "图书馆测试")
    let resolve: @MainActor @Sendable () -> Void
    func fetchSchedule(campus: Campus, date: Date, categoryId: Int?) async throws -> LibraryScheduleSnapshot {
        let cabin = LibraryCabin(id: "7", name: "静音舱", floor: "1楼", categoryId: 1, categoryName: "静音舱",
            campus: campus, spaceType: .silentPod, slots: [.init(id: "time", startTime: "14:00", endTime: "16:00", status: .available)])
        return .init(campus: campus, date: date, categories: [], cabins: [cabin], isMockData: true)
    }
    func submitReservation(_ request: LibraryBookingRequest) async throws -> BookingSubmitResult {
        await resolve()
        return .init(message: "图书馆确认预约")
    }
    func fetchMyReservations() async throws -> [MyReservationItem] { [] }
}

@MainActor
final class BookingReceiptTests: XCTestCase {
    private func withManager(_ body: @MainActor (LostReceiptSports, AuthenticationManager, @MainActor () -> ReservationManager) async throws -> Void) async throws {
        let suite = "test.receipt.\(UUID())", folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let sports = LostReceiptSports()
        let auth = AuthenticationManager(localStore: LocalSecretStore(directory: folder), defaults: defaults)
        auth.saveSportsSession(identity: .init(userId: "fixture-A", userName: "A"))
        try await body(sports, auth) {
            ReservationManager(libraryProvider: MockLibraryProvider(), sportsProvider: sports, settings: SettingsStore(defaults: defaults),
                networkMonitor: NetworkMonitor(), authManager: auth, cacheManager: CacheManager(directoryURL: folder))
        }
    }

    func testNetworkOnlyRejectsLateHistoryAndStillAllowsManualRefresh() async throws {
        try await withManager { sports, _, make in
            let manager = make()
            await manager.refreshSports()
            let slot = try XCTUnwrap(manager.sportsState.payload?.slots.first)
            await sports.setRecords([record(slot)])
            await sports.succeedHolding(at: .history)
            let old = Task { await manager.refreshMyReservations() }
            await sports.waitForHold()
            manager.settings.backgroundMode = .networkOnly
            await manager.configureBackground()
            XCTAssertFalse(manager.isRefreshingReservations)
            await sports.release()
            await old.value
            XCTAssertTrue(manager.staleReservationSources.contains(.sports))
            XCTAssertTrue(manager.unpaidSportsOrders.isEmpty)
            await manager.refreshMyReservations()
            XCTAssertFalse(manager.staleReservationSources.contains(.sports))
            XCTAssertEqual(manager.unpaidSportsOrders.count, 1)
        }
    }

    private func record(_ slot: SportsVenueSlot, resource: String? = "court-id", status: ReservationRecordStatus = .pendingPayment,
                        date: String? = nil, time: String? = nil, id: String = "order") -> MyReservationItem {
        .init(id: id, system: .sports, title: slot.courtNumber, location: slot.venueName, dateText: date ?? slot.dateText,
              timeRange: time ?? slot.timeRange, status: status, paymentOrderID: id, bookingResourceID: resource,
              officialURL: SportsVenueSlot.myBookingURL, isMockData: false)
    }

    func testLostReceiptFindsExactOfficialOrderWithoutSecondPostOrOpeningPayment() async throws {
        try await withManager { sports, _, make in
            let manager = make()
            await manager.refreshSports()
            let slot = try XCTUnwrap(manager.sportsState.payload?.slots.first)
            await sports.setRecords([record(slot)])
            let result = try await manager.submitSportsBooking(slot: slot)
            XCTAssertTrue(result.message.contains("学校记录"))
            XCTAssertTrue(manager.receiptWasConfirmed(manager.receiptKey(for: slot)))
            XCTAssertTrue(manager.bookingToast?.detail?.contains("待支付") == true)
            XCTAssertNil(manager.autoPaymentOrderID)
            XCTAssertFalse(manager.requestPaymentSelection)
            _ = try await manager.submitSportsBooking(slot: slot)
            let posts = await sports.posts
            XCTAssertEqual(posts, 1)
        }
    }

    func testUncertainReceiptPersistsChecksOnlyAndNeverMatchesOtherCourtDateTimeOrCancelledRecord() async throws {
        try await withManager { sports, auth, make in
            let manager = make()
            await manager.refreshSports()
            let slot = try XCTUnwrap(manager.sportsState.payload?.slots.first)
            let key = manager.receiptKey(for: slot)
            await sports.setRecords([record(slot, resource: nil), record(slot, resource: "other"), record(slot, status: .cancelled),
                                     record(slot, date: "1999-01-01"), record(slot, time: "14:00-16:00")])
            do { _ = try await manager.submitSportsBooking(slot: slot); XCTFail("No matching order") }
            catch BookingReceiptError.pending(let url, _) { XCTAssertEqual(url, SportsVenueSlot.myBookingURL) }
            XCTAssertTrue(manager.isBookingProtected(key))
            let reopened = make()
            XCTAssertTrue(reopened.isBookingProtected(key))
            await sports.setRecords([record(slot), record(slot, id: "ambiguous")])
            do { _ = try await reopened.submitSportsBooking(slot: slot); XCTFail("Multiple matching orders") }
            catch BookingReceiptError.pending { }
            let posts = await sports.posts
            XCTAssertEqual(posts, 1)
            auth.saveSportsSession(identity: .init(userId: "fixture-B", userName: "B"))
            XCTAssertFalse(reopened.isBookingProtected(reopened.receiptKey(for: slot)))
            let readsBeforeSwitch = await sports.reads
            await reopened.checkPendingReceipt(key)
            let readsAfterSwitch = await sports.reads
            XCTAssertEqual(readsBeforeSwitch, readsAfterSwitch, "A delayed UI action cannot check another account's orders")
            reopened.allowNewBooking(afterChecking: key)
            XCTAssertTrue(reopened.isBookingProtected(key), "Another account cannot release this hold")
            auth.saveSportsSession(identity: .init(userId: "fixture-A", userName: "A"))
            reopened.allowNewBooking(afterChecking: key)
            XCTAssertFalse(reopened.isBookingProtected(key))
            let afterRelease = await sports.posts
            XCTAssertEqual(afterRelease, 1, "Releasing protection does not make a request")
        }
    }

    func testSwitchDuringSubmissionOrEitherRefreshCannotShowOrPayPreviousOwnersOrder() async throws {
        for boundary in LostReceiptSports.Boundary.allCases {
            try await withManager { sports, auth, make in
                let manager = make()
                await manager.refreshSports()
                let slot = try XCTUnwrap(manager.sportsState.payload?.slots.first)
                let original = manager.receiptKey(for: slot)
                await sports.succeedHolding(at: boundary)
                let submit = Task { try await manager.submitSportsBooking(slot: slot) }
                await sports.waitForHold()
                auth.saveSportsSession(identity: .init(userId: "fixture-B", userName: "B"))
                XCTAssertNil(manager.bookingToast, "A's existing success toast must disappear for B")
                await sports.release()
                do { _ = try await submit.value; XCTFail("Previous account action must stop") }
                catch BookingReceiptError.ownerChanged { manager.presentBookingError(BookingReceiptError.ownerChanged) }
                XCTAssertNil(manager.bookingToast)
                XCTAssertNil(manager.autoPaymentOrderID)
                XCTAssertFalse(manager.consumePaymentSelection())
                XCTAssertTrue(manager.isBookingProtected(original), "A can check this order after switching back")
                XCTAssertFalse(manager.isBookingProtected(manager.receiptKey(for: slot)))
                let posts = await sports.posts
                XCTAssertEqual(posts, 1)
            }
        }
    }

    func testLibraryCanResolveItsNumericAccountDuringSubmissionWithSameToken() async throws {
        let suite = "test.receipt.library.\(UUID())", folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let auth = AuthenticationManager(localStore: LocalSecretStore(directory: folder), defaults: defaults)
        auth.saveLibrarySession(token: "fixture-token", accountHint: nil, accNo: nil)
        let library = ResolvingLibraryAccount { auth.saveLibraryAccNo(42) }
        let manager = ReservationManager(libraryProvider: library, sportsProvider: MockSportsProvider(),
            settings: SettingsStore(defaults: defaults), networkMonitor: NetworkMonitor(), authManager: auth,
            cacheManager: CacheManager(directoryURL: folder))
        await manager.refreshLibrary()
        let request = LibraryBookingRequest(devId: 7, cabinName: "静音舱", floor: "1楼", date: manager.selectedLibraryDate,
                                           startTime: "14:00", endTime: "15:00")
        let before = manager.receiptKey(for: request)
        let result = try await manager.submitLibraryBooking(request)
        let after = manager.receiptKey(for: request)
        XCTAssertNotEqual(before.owner, after.owner)
        XCTAssertEqual(result.message, "图书馆确认预约")
        XCTAssertEqual(manager.bookingToast?.kind, .success)
        XCTAssertFalse(manager.isBookingProtected(before))
        XCTAssertFalse(manager.isBookingProtected(after))
    }

    func testPaymentQueuedForAIsNotConsumedByB() async throws {
        try await withManager { _, auth, make in
            let manager = make()
            manager.schedulePaymentIfIdentified(orderID: "order-A")
            auth.saveSportsSession(identity: .init(userId: "fixture-B", userName: "B"))
            XCTAssertNil(manager.consumeAutoPaymentOrderID())
            manager.schedulePaymentIfIdentified(orderID: nil)
            auth.saveSportsSession(identity: .init(userId: "fixture-C", userName: "C"))
            XCTAssertFalse(manager.consumePaymentSelection())
        }
    }

    func testOfficialRejectionDoesNotLeavePendingReceiptOrQueryHistory() async throws {
        try await withManager { sports, _, make in
            let manager = make()
            await manager.refreshSports()
            let slot = try XCTUnwrap(manager.sportsState.payload?.slots.first)
            await sports.rejectExplicitly()
            let before = await sports.reads
            do { _ = try await manager.submitSportsBooking(slot: slot); XCTFail("Rejected booking") }
            catch let error as ProviderError { XCTAssertEqual(error.userMessage, "这个场地已被占用") }
            let after = await sports.reads
            XCTAssertEqual(before, after)
            XCTAssertFalse(manager.isBookingProtected(manager.receiptKey(for: slot)))
        }
    }
}
