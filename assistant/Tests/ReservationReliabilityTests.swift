import XCTest
import UserNotifications
@testable import SZUReservationAssistant

final class ReservationReliabilityTests: XCTestCase {
    private func date(_ time: String) -> Date {
        NotificationManager.parseStartDate(dateText: "2099-02-03", timeRange: time)!
    }

    private func order(_ status: ReservationRecordStatus = .upcoming, id: String = "private-id",
                       time: String = "14:00-15:00", submitted: Date? = nil) -> MyReservationItem {
        MyReservationItem(id: id, system: .sports, title: "羽毛球", location: "2 号场",
            dateText: "2099-02-03", timeRange: time, status: status, priceText: "¥8",
            paymentOrderID: "private-payment-id", submittedAt: submitted, bookingResourceID: "private-resource-id",
            officialURL: URL(string: "https://example.invalid/private-url")!, isMockData: false)
    }

    func testPagesRejectDuplicateMissingRowsOrDriftingTotals() throws {
        var withTotal = ReservationHistoryPages(pageSize: 2)
        XCTAssertFalse(try withTotal.isComplete(ids: ["1", "2"], total: 3))
        XCTAssertEqual(withTotal.number, 2)
        var copy = withTotal
        XCTAssertThrowsError(try copy.isComplete(ids: ["1"], total: 3))
        copy = withTotal
        XCTAssertThrowsError(try copy.isComplete(ids: [""], total: 3))
        copy = withTotal
        XCTAssertThrowsError(try copy.isComplete(ids: [], total: 3))
        copy = withTotal
        XCTAssertThrowsError(try copy.isComplete(ids: ["3"], total: 4))
        XCTAssertTrue(try withTotal.isComplete(ids: ["3"], total: 3))
        var noTotal = ReservationHistoryPages(pageSize: 2)
        XCTAssertFalse(try noTotal.isComplete(ids: ["1", "2"], total: nil))
        XCTAssertTrue(try noTotal.isComplete(ids: [], total: nil))
    }

    func testLibraryFollowsNextPageAndInactiveMaskOverridesUpcoming() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HistoryPageFixture.self]
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = LiveLibraryProvider(session: session, tokenReader: { "offline-test" },
                                            useOffCampusProxyResolver: { false }, cookieHeaderProvider: { _ in nil })
        let rows = try await provider.fetchMyReservations()
        XCTAssertEqual(rows.count, 21)
        XCTAssertEqual(rows.first?.status, .completed)
        XCTAssertEqual(rows.last?.id, "library-20")
        XCTAssertEqual(rows.last?.status, .upcoming)
    }

    func testMismatchedOwnerCannotReplaceAccountHistory() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HistoryPageFixture.self]
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let lib = LiveLibraryProvider(session: session, tokenReader: { "unused" }, accNoReader: { 567 },
            useOffCampusProxyResolver: { false }, cookieHeaderProvider: { _ in nil })
        let sports = LiveSportsProvider(session: session, identityReader: { .init(userId: "different", userName: "test") },
                                        cookieHeaderProvider: { _ in nil })
        for rows in [try await lib.fetchMyReservations(), try await sports.fetchMyReservations()] {
            XCTAssertThrowsError(try MyReservationItem.checkHistoryOwner(rows))
            XCTAssertTrue(rows.contains(where: { $0.ownerMismatch == true && $0.status == .unverified }))
            XCTAssertNoThrow(try MyReservationItem.checkHistoryOwner(rows.filter { $0.ownerMismatch != true }))
        }
    }

    func testSportsAndPaymentPageReaderKeepsLastOrderAndRejectsTruncation() async throws {
        let rows = try await LiveSportsProvider.orderRows { page, size in
            XCTAssertEqual(size, 50)
            guard page <= 2 else { throw URLError(.badServerResponse) }
            let ids = page == 1 ? Array(1...50) : [51]
            let rows = ids.map { ["WID": String($0)] }
            return try JSONSerialization.data(withJSONObject: ["datas": ["myBookingInfo": ["rows": rows, "totalSize": "51"]]])
        }
        XCTAssertEqual(rows.count, 51)
        XCTAssertEqual(rows.last?["WID"] as? String, "51")
        do {
            _ = try await LiveSportsProvider.orderRows { _, _ in Data(#"{"rows":[],"totalSize":1}"#.utf8) }
            XCTFail("Incomplete history must not clear reminders or authorize payment")
        } catch is ProviderError {}
    }

    func testSportsUnknownStatusCannotProduceConfirmationOrPendingPayment() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HistoryPageFixture.self]
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = LiveSportsProvider(session: session, identityReader: { nil }, cookieHeaderProvider: { _ in nil })
        let rows = try await provider.fetchMyReservations()
        XCTAssertEqual(rows.map(\.status), [.unverified, .pendingPayment, .upcoming])
        XCTAssertNil(rows.first?.paymentOrderID)
        XCTAssertEqual(rows[1].submittedAt, date("13:23"))
        XCTAssertEqual(rows[1].paymentAge(at: date("13:43")), "已下单 20 分钟")
        XCTAssertEqual(SportsPaymentService.state(of: ["SFZF": "1", "VERIFY_TYPE": "new"]), .unknown)
        XCTAssertEqual(SportsPaymentService.state(of: ["SFZF": "1"]), .unknown)
        XCTAssertEqual(SportsPaymentService.state(of: ["SFZF": "0", "VERIFY_TYPE": "YY_WZF", "YYZT": "CG_WC"]), .unknown)
    }

    func testOlderPaymentsFirstAndShareTextDoesNotIncludeOrderData() {
        let early = order(.pendingPayment, id: "A", time: "19:00-20:00", submitted: date("08:00"))
        let late = order(.pendingPayment, id: "B", time: "09:00-10:00", submitted: date("08:30"))
        let unknown = order(.pendingPayment, id: "C")
        XCTAssertEqual(MyReservationItem.ordered([unknown, late, early]).map(\.id), ["A", "B", "C"])
        XCTAssertNil(unknown.paymentAge(at: date("08:35")))
        XCTAssertNil(late.paymentAge(at: date("08:20")))
        XCTAssertEqual(order().shareText, "羽毛球\n2 号场\n2099-02-03 14:00-15:00")
        XCTAssertEqual(order(time: "23:00-24:00").endDate, date("00:00").addingTimeInterval(86400))
        XCTAssertNil(order(time: "unknown").endDate)
    }

    func testSchoolClockDisallowsInvalidDatesAndAcceptsSecondPrecision() {
        XCTAssertNil(NotificationManager.parseStartDate(dateText: "2099-02-29", timeRange: "12:03"))
        XCTAssertNil(NotificationManager.parseStartDate(dateText: "2099-02-03", timeRange: "24:10"))
        XCTAssertEqual(order(time: "14:02:30-16:05:00").startDate, date("14:02").addingTimeInterval(30))
        XCTAssertEqual(order(time: "14:02:30-16:05:00").endDate, date("16:05"))
    }

    @MainActor
    func testArrivalAndEndHaveDistinctScopedIDsAndRouteToSameOrder() throws {
        for lead in [5, 15, 30] {
            let result = NotificationManager.reminders(for: order(), owner: "fixture", now: date("13:00"),
                leadMinutes: lead, endReminderEnabled: true, previous: nil)
            XCTAssertEqual(result.count, 2)
            let arrival = try XCTUnwrap(result.first), end = try XCTUnwrap(result.last)
            XCTAssertEqual(arrival.fire, date("14:00").addingTimeInterval(-Double(lead * 60)))
            XCTAssertEqual(end.fire, date("14:50"))
            XCTAssertNotEqual(end.id, arrival.id)
            for reminder in result {
                let request = reminder.request
                XCTAssertEqual(request.content.userInfo["rowID"] as? String, order().rowID)
                XCTAssertEqual(request.content.userInfo["owner"] as? String, "fixture")
                XCTAssertEqual((request.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate(), reminder.fire)
            }
        }
    }

    @MainActor
    func testCatchUpIsOncePerStartAndNeverOnUnknownPaymentOrCancellation() throws {
        let now = date("13:55")
        func plans(_ status: ReservationRecordStatus, prior: NotificationManager.Arrival? = nil) -> [NotificationManager.Reminder] {
            NotificationManager.reminders(for: order(status), owner: "fixture", now: now, leadMinutes: 15,
                                           endReminderEnabled: false, previous: prior)
        }
        let first = try XCTUnwrap(plans(.upcoming).first)
        XCTAssertTrue(first.fire > now && first.fire <= now.addingTimeInterval(3))
        let previous = NotificationManager.Arrival(start: date("14:00"), fire: first.fire)
        XCTAssertTrue(NotificationManager.reminders(for: order(), owner: "fixture", now: now.addingTimeInterval(30),
            leadMinutes: 15, endReminderEnabled: false, previous: previous).isEmpty)
        XCTAssertTrue(plans(.upcoming, prior: .init(start: date("14:00"), fire: date("13:45"))).isEmpty)
        XCTAssertFalse(plans(.upcoming, prior: .init(start: date("13:00"), fire: date("12:45"))).isEmpty)
        for status in [ReservationRecordStatus.unverified, .pendingPayment, .cancelled, .completed, .active] {
            XCTAssertTrue(plans(status).isEmpty)
        }
        let active = NotificationManager.reminders(for: order(.active), owner: "fixture", now: date("14:01"),
                                                   leadMinutes: 15, endReminderEnabled: true, previous: previous)
        XCTAssertEqual(active.map(\.fire), [date("14:50")])
    }

    @MainActor
    func testEndReminderFollowsOfflineOptOutCancellationAndOwnerChanges() {
        let id = NotificationManager.scope(.sports, "fixture") + order().id
        let end = NotificationManager.endID(for: id)
        func obsolete(owner: String = "fixture", verified: Bool = false, muted: Bool = false, endOn: Bool = true) -> [String] {
            NotificationManager.obsoleteIDs(existing: [id, end, "unrelated"], owners: [.sports: owner],
                authoritative: verified ? [.sports] : [], desired: [], enabled: true, muted: muted ? [id] : [],
                endReminderEnabled: endOn)
        }
        XCTAssertEqual(obsolete(), [])
        XCTAssertEqual(obsolete(endOn: false), [end])
        XCTAssertEqual(obsolete(muted: true), [id, end])
        XCTAssertEqual(obsolete(verified: true), [id, end])
        XCTAssertEqual(obsolete(owner: "other"), [id, end])
    }
}

/// Every URL is intercepted. No cookie reader, school account or public network participates.
private final class HistoryPageFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        do {
            let data: Data
            if url.path.hasSuffix("myBookingInfo.do") {
                data = Data(#"{"rows":[{"WID":"a","YYRGH":"fixture","SFZF":"1","VERIFY_TYPE":"new"},{"WID":"b","SFZF":"0","VERIFY_TYPE":"YY_WZF","CJSJ":"2099-02-03 13:23:00"},{"WID":"c","SFZF":1,"VERIFY_TYPE":"YY_CG"}]}"#.utf8)
            } else {
                let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "page" }?.value
                guard page == "1" || page == "2" else { throw URLError(.badURL) }
                let ids = page == "1" ? Array(0..<20) : [20]
                let rows: [[String: Any]] = ids.map { ["uuid": "library-\($0)", "appAccNo": 321, "resvStatus": $0 == 0 ? 130 : 2] }
                data = try JSONSerialization.data(withJSONObject: ["code": 0, "count": 21, "data": rows])
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
