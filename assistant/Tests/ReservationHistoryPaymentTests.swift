import XCTest
@testable import SZUReservationAssistant

private func historyItem(_ id: String, source: ReservationSystemKind = .sports, status: ReservationRecordStatus = .upcoming,
                         date: String = "2099-09-09") -> MyReservationItem {
    MyReservationItem(id: id, system: source, title: id, location: "示例场馆", dateText: date, timeRange: "13:00-14:00",
        status: status, paymentOrderID: status == .pendingPayment ? id : nil,
        officialURL: URL(string: "https://example.invalid")!, isMockData: false)
}

private actor HistorySports: SportsProviderProtocol {
    nonisolated let sourceKind: DataSourceKind = .live
    private var result: Result<[MyReservationItem], ProviderError> = .success([])
    private(set) var historyReads = 0
    func set(_ result: Result<[MyReservationItem], ProviderError>) { self.result = result }
    func fetchMyReservations() async throws -> [MyReservationItem] {
        historyReads += 1
        return try result.get()
    }
    func fetchSchedule(campus: Campus, date: Date, sportType: String?, bookingMode: SportsBookingMode,
                       selectedTimeRange: String?) async throws -> SportsScheduleSnapshot {
        try await MockSportsProvider().fetchSchedule(campus: campus, date: date, sportType: sportType,
            bookingMode: bookingMode, selectedTimeRange: selectedTimeRange)
    }
    func submitReservation(slot: SportsVenueSlot) async throws -> BookingSubmitResult { throw ProviderError.parseError("fixture") }
}

private actor FixturePayment: SportsPaymentProviding {
    var ids: [String] = ["first", "chosen"]
    var quoted: [String] = []
    private(set) var verificationReads = 0
    func unpaidOrders() async throws -> [SportsUnpaidOrder] {
        verificationReads += 1
        return ids.map { SportsUnpaidOrder(id: $0, dhid: "D-" + $0, sportName: "同项目", venueName: "同场馆", courtName: "1",
            timeRange: "08:00-09:00", submittedAt: "", verifyType: "YY_WZF") }
    }
    func quote(for order: SportsUnpaidOrder) async throws -> SportsPaymentQuote {
        quoted.append(order.id)
        return SportsPaymentQuote(totalText: "10", balanceText: "0", channelAmountText: "10",
            channels: [SportsPaymentChannel(kind: .campusCard, actionURL: URL(string: "https://example.invalid")!, fields: [:])])
    }
    func paymentState(orderID: String) async -> SportsPaymentState { .unknown }
}

@MainActor
final class ReservationHistoryPaymentTests: XCTestCase {
    func testSectionOrderUsesStartTimeAndHistoryIsDescending() {
        let now = NotificationManager.parseStartDate(dateText: "2099-01-02", timeRange: "15:00")!
        let items = [historyItem("ended", status: .completed, date: "2099-01-01"),
                     historyItem("later", date: "2099-01-05"), historyItem("pay", status: .pendingPayment),
                     historyItem("earlier", date: "2099-01-04"), historyItem("passed", date: "2099-01-02")]
        XCTAssertEqual(MyReservationItem.ordered(items, at: now).map(\.id), ["pay", "earlier", "later", "passed", "ended"])
    }

    func testNotificationDiffPreservesFailedSourceAndRemovesOtherAccounts() {
        let lib = NotificationManager.scope(.library, "A") + "1"
        let old = NotificationManager.scope(.sports, "old") + "2"
        let changed = NotificationManager.scope(.sports, "B") + "3"
        let retained = NotificationManager.scope(.sports, "B") + "4"
        let input = [lib, old, changed, retained, "another-feature"]
        let deleted = NotificationManager.obsoleteIDs(existing: input, owners: [.library: "A", .sports: "B"],
            authoritative: [.sports], desired: [retained], enabled: true)
        XCTAssertEqual(Set(deleted), [old, changed])
        XCTAssertEqual(Set(NotificationManager.obsoleteIDs(existing: input, owners: [:], authoritative: [],
            desired: [], enabled: false)), Set(input.dropLast()))
    }

    func testPaymentClassifiesOfficialFlagsIncludingUnknown() {
        XCTAssertEqual(SportsPaymentService.state(of: ["SFZF": 1, "VERIFY_TYPE": "YY_CG"]), .paid)
        XCTAssertEqual(SportsPaymentService.state(of: ["SFZF": "1", "VERIFY_TYPE": "YY_WZF"]), .unknown)
        XCTAssertEqual(SportsPaymentService.state(of: ["SFZF": "0", "VERIFY_TYPE": "YY_WZF"]), .unpaid)
        XCTAssertEqual(SportsPaymentService.state(of: ["SFZF": "0", "VERIFY_TYPE": "QX_WZF"]), .cancelled)
        XCTAssertEqual(SportsPaymentService.state(of: [:]), .unknown)
    }

    func testMissingAmountCannotUseAdjacentFieldOrOpenGateway() {
        let form = "<form action='https://olepay.szu.edu.cn/Order/CreateOrder'><input name='praram1' value='ZFFS:YKT'></form>"
        let adjacent = "<span>共需要支付：</span><b>未返回</b><span>可用余额合计：</span>10.00元 本次渠道支付金额：10.00元"
        XCTAssertNil(SportsPaymentService.firstNumber(after: "共需要支付", in: adjacent))
        XCTAssertThrowsError(try SportsPaymentService.parseQuote(adjacent + form))
        XCTAssertEqual(SportsPaymentService.firstNumber(after: "共需要支付", in: "共需要支付：&nbsp;¥12.00元"), "12.00")
        let malformed = adjacent.replacingOccurrences(of: "未返回", with: "12.345元")
        XCTAssertThrowsError(try SportsPaymentService.parseQuote(malformed + form))
    }

    func testPaymentPasswordAndLibraryAccountDoNotCrossAccounts() {
        let env = FixtureEnvironment()
        defer { env.clean() }
        env.auth.saveSportsSession(identity: .init(userId: "test-A", userName: "A"))
        XCTAssertTrue(env.auth.savePaymentPassword("sample"))
        env.auth.saveSportsSession(identity: .init(userId: "test-B", userName: "B"))
        XCTAssertNil(env.auth.paymentPassword)
        env.auth.saveSportsSession(identity: .init(userId: "test-A", userName: "A"))
        XCTAssertEqual(env.auth.paymentPassword, "sample")
        env.auth.saveLibrarySession(token: "sample-A", accountHint: "A", accNo: 11)
        env.auth.saveLibrarySession(token: "sample-B", accountHint: nil, accNo: nil)
        XCTAssertNil(env.auth.readLibraryAccNo())
    }

    func testExactOrderOrNoPaymentAndNoDuplicatePresentation() async throws {
        let env = FixtureEnvironment()
        defer { env.clean() }
        let payment = FixturePayment()
        let manager = env.manager(sports: HistorySports(), payment: payment)
        env.auth.saveSportsSession(identity: .init(userId: "test-A", userName: "A"))
        XCTAssertNil(env.auth.paymentPassword)
        let context = try await manager.preparePayment(orderID: "chosen")
        XCTAssertEqual(context.order.id, "chosen")
        XCTAssertEqual(context.password, "")
        do {
            _ = try await manager.preparePayment(orderID: "expired")
            XCTFail("Must not open the first unrelated order")
        } catch let error as SportsPaymentError { XCTAssertEqual(error, .noUnpaidOrder) }
        let ids = await payment.quoted
        XCTAssertEqual(ids, ["chosen"])
        manager.schedulePaymentIfIdentified(orderID: nil)
        XCTAssertTrue(manager.consumePaymentSelection())
        XCTAssertFalse(manager.consumePaymentSelection())
        XCTAssertNil(manager.consumeAutoPaymentOrderID())
        manager.schedulePaymentIfIdentified(orderID: "chosen")
        XCTAssertEqual(manager.consumeAutoPaymentOrderID(), "chosen")
        XCTAssertNil(manager.consumeAutoPaymentOrderID())
        env.auth.saveSportsSession(identity: .init(userId: "test-B", userName: "B"))
        await manager.finishPaymentFlow(orderID: context.order.id, owner: context.owner, state: .paid)
        XCTAssertNil(manager.paymentStatusMessage)
    }

    func testFullRefreshReadsSportsOrdersOnceAndPaymentIndependentlyRechecksWID() async throws {
        let env = FixtureEnvironment()
        defer { env.clean() }
        let sports = HistorySports(), payment = FixturePayment()
        let manager = env.manager(sports: sports, payment: payment)
        env.auth.saveSportsSession(identity: .init(userId: "test-A", userName: "A"))
        let pending = historyItem("chosen", status: .pendingPayment)
        await sports.set(.success([pending, historyItem("old", status: .cancelled)]))

        await manager.refreshAll()
        let reads = await sports.historyReads, verifications = await payment.verificationReads
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(verifications, 0)
        XCTAssertEqual(manager.sportsPaymentSummary, "1 笔待处理")
        XCTAssertEqual(manager.unpaidSportsOrders, [pending])
        XCTAssertTrue(manager.canPaySportsOrder(pending))

        let context = try await manager.preparePayment(orderID: "chosen")
        let checks = await payment.verificationReads
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(context.order.id, "chosen")
        // The verification fixture also returned "first". It must not overwrite display history.
        XCTAssertEqual(manager.unpaidSportsOrders, [pending])
    }

    func testPendingCountMarksStaleAndHidesOldAccountOnFailedSwitch() async {
        let env = FixtureEnvironment()
        defer { env.clean() }
        let sports = HistorySports(), payment = FixturePayment()
        let manager = env.manager(sports: sports, payment: payment,
            library: MockLibraryProvider(simulationProvider: { .serverError }))
        let order = historyItem("A-order", status: .pendingPayment)
        env.auth.saveSportsSession(identity: .init(userId: "test-A", userName: "A"))
        await sports.set(.success([order]))
        await manager.refreshMyReservations()
        // A failing library source does not make current sports orders stale.
        XCTAssertTrue(manager.staleReservationSources.contains(.library))
        XCTAssertEqual(manager.sportsPaymentSummary, "1 笔待处理")
        await sports.set(.failure(.networkUnavailable("offline")))
        await manager.refreshMyReservations()
        XCTAssertEqual(manager.unpaidSportsOrders, [order])
        XCTAssertEqual(manager.sportsPaymentSummary, "上次 1 笔 · 待核对")
        XCTAssertFalse(manager.canPaySportsOrder(order))

        env.auth.saveSportsSession(identity: .init(userId: "test-B", userName: "B"))
        await manager.refreshMyReservations()
        XCTAssertTrue(manager.unpaidSportsOrders.isEmpty)
        XCTAssertEqual(manager.sportsPaymentSummary, "状态待核对")
        await sports.set(.success([]))
        await manager.refreshMyReservations()
        XCTAssertEqual(manager.sportsPaymentSummary, "无待支付")
    }

    func testPartialFailureKeepsOwnCacheAcrossLaunchAndNeverShowsDifferentAccount() async {
        let env = FixtureEnvironment()
        defer { env.clean() }
        let sports = HistorySports(), payment = FixturePayment()
        env.auth.saveSportsSession(identity: .init(userId: "test-A", userName: "A"))
        await sports.set(.success([historyItem("A-order")]))
        let manager = env.manager(sports: sports, payment: payment)
        await manager.refreshMyReservations()
        XCTAssertTrue((manager.myReservationsState.payload ?? []).contains { $0.id == "A-order" })
        await sports.set(.failure(.networkUnavailable("offline")))
        let restarted = env.manager(sports: sports, payment: payment)
        await restarted.refreshMyReservations()
        XCTAssertTrue((restarted.myReservationsState.payload ?? []).contains { $0.id == "A-order" })
        XCTAssertTrue(restarted.staleReservationSources.contains(.sports))
        env.auth.saveSportsSession(identity: .init(userId: "test-B", userName: "B"))
        await restarted.refreshMyReservations()
        XCTAssertFalse((restarted.myReservationsState.payload ?? []).contains { $0.id == "A-order" })
        env.auth.saveSportsSession(identity: .init(userId: "test-A", userName: "A"))
        await sports.set(.success([]))
        await restarted.refreshMyReservations()
        XCTAssertFalse((restarted.myReservationsState.payload ?? []).contains { $0.id == "A-order" })
        XCTAssertFalse(restarted.staleReservationSources.contains(.sports))
    }
}

@MainActor
private struct FixtureEnvironment {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "szu.history.\(UUID().uuidString)"
    let defaults: UserDefaults
    let auth: AuthenticationManager
    init() {
        defaults = UserDefaults(suiteName: suite)!
        auth = AuthenticationManager(localStore: LocalSecretStore(directory: folder, namespace: "fixture"), defaults: defaults)
    }
    func manager(sports: any SportsProviderProtocol, payment: any SportsPaymentProviding,
                 library: any LibraryProviderProtocol = MockLibraryProvider()) -> ReservationManager {
        ReservationManager(libraryProvider: library, sportsProvider: sports, settings: SettingsStore(defaults: defaults),
            networkMonitor: NetworkMonitor(), authManager: auth, cacheManager: CacheManager(directoryURL: folder),
            notificationManager: NotificationManager(defaults: defaults), paymentService: payment)
    }
    func clean() {
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suite)
    }
}
