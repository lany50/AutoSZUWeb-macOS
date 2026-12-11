import XCTest
@testable import SZUReservationAssistant

@MainActor
final class CommunityHistoryServiceTests: XCTestCase {
    typealias Failure = CommunityHistoryService.Failure
    struct Reply {
        let path: String
        let data: [String: Any]
        var code = 200
        var status = 200
        var responseURL: URL? = nil
    }
    private func current(_ card: Any = "111") -> Reply {
        Reply(path: "/venue-api/user/current", data: ["cardNo": card])
    }
    private func page(_ index: Int, _ rows: [[String: Any]], total: Int?) -> Reply {
        var data: [String: Any] = ["list": rows]
        if let total { data["total"] = total }
        return Reply(path: "/venue-api/boothReservation/my?current=\(index)&pageSize=30", data: data)
    }
    private func row(_ id: Int, _ status: Int = 0) -> [String: Any] {
        ["id": id, "user": ["cardNo": 111], "status": status,
         "date": "2027-01-01", "reservationStartTime": "23:30", "reservationEndTime": "00:00",
         "booth": ["name": "示例琴房", "campus": "粤海", "community": "时光"],
         "evidences": ["fixture-private-file"], "phone": "fixture-private-phone"]
    }
    private func read(_ sequence: [Reply], emptyCookies: Bool = false) async throws -> [MyReservationItem] {
        var remaining = sequence
        let now = ISO8601DateFormatter().date(from: "2026-12-31T00:00:00Z")!
        func cookie(_ name: String, _ domain: String, _ path: String = "/", secure: Bool = false) -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "fake", .domain: domain, .path: path]
            if secure { properties[.secure] = "TRUE" }
            return HTTPCookie(properties: properties)!
        }
        let items = [cookie("venue", "swzx.szu.edu.cn", "/venue-api"),
                     cookie("wrongPath", "swzx.szu.edu.cn", "/elsewhere"),
                     cookie("secure", "swzx.szu.edu.cn", secure: true),
                     cookie("other", "elsewhere.invalid")]
        defer { XCTAssertTrue(remaining.isEmpty, "All and only expected requests must be made") }
        return try await CommunityHistoryService.read(accounts: ["111", "222"], now: now,
            cookies: { emptyCookies ? [] : items }, send: { req in
                let next = try XCTUnwrap(remaining.isEmpty ? nil : remaining.removeFirst())
                XCTAssertEqual(req.url?.absoluteString, "http://swzx.szu.edu.cn" + next.path)
                XCTAssertEqual(req.httpMethod, "GET")
                XCTAssertEqual(req.value(forHTTPHeaderField: "Cookie"), "venue=fake")
                XCTAssertNil(req.httpBody)
                XCTAssertFalse(req.httpShouldHandleCookies)
                let resp = HTTPURLResponse(url: next.responseURL ?? req.url!, statusCode: next.code, httpVersion: nil, headerFields: nil)!
                return (try JSONSerialization.data(withJSONObject: ["status": next.status, "data": next.data]), resp)
            })
    }
    private func expect(_ error: Failure, _ sequence: [Reply], emptyCookies: Bool = false) async {
        do { _ = try await read(sequence, emptyCookies: emptyCookies); XCTFail("Expected rejection") }
        catch let actual as Failure { XCTAssertEqual(actual, error) }
        catch { XCTFail("Unexpected error \(error)") }
    }

    func testReadsEveryPageBetweenIdentityChecksAndDropsPrivateFields() async throws {
        let first = (1...30).map { row($0) }
        let result = try await read([current(), page(1, first, total: 31), page(2, [row(31)], total: 31), current(111)])
        XCTAssertEqual(result.count, 31)
        let item = try XCTUnwrap(result.last)
        XCTAssertEqual(item.id, "31"); XCTAssertEqual(item.title, "示例琴房"); XCTAssertEqual(item.system, .community)
        XCTAssertEqual(item.dateText, "2027-01-01"); XCTAssertEqual(item.timeRange, "23:30-00:00"); XCTAssertEqual(item.status, .upcoming)
        XCTAssertEqual(item.officialURL, CommunityPortalDestination.history.url)
        let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        for privateText in ["fixture-private", "cardNo", "evidences", "phone", "111"] {
            XCTAssertFalse(encoded.contains(privateText))
        }
    }

    func testKnownStatusesCancellationOverrideUnknownStateAndFullDates() async throws {
        var moved = row(1)
        moved["startDateTime"] = "2027-01-01T16:00:00Z"; moved["endDateTime"] = "2027-01-02T00:30:00+08:00"
        var cancelled = row(6)
        cancelled["cancellationReason"] = "MATERIAL_REJECTED"
        let rows = [moved, row(2, 1), row(3, 2), row(4, 3), row(5, 77), cancelled]
        let result = try await read([current(), page(1, rows, total: nil), current()])
        XCTAssertEqual(result.map(\.status), [.upcoming, .cancelled, .completed, .completed, .cancelled])
        XCTAssertEqual(result.first?.dateText, "2027-01-02"); XCTAssertEqual(result.first?.timeRange, "00:00-00:30")
    }

    func testGuestWrongOwnerAndMidFetchAccountSwitchAreDiscarded() async {
        await expect(.signedOut, [], emptyCookies: true)
        await expect(.signedOut, [current(NSNull())])
        await expect(.differentAccount, [current("another")])
        var foreign = row(1); foreign["user"] = ["cardNo": "another"]
        await expect(.differentAccount, [current(), page(1, [foreign], total: 1)])
        await expect(.differentAccount, [current(), page(1, [], total: 0), current("222")])
        var lost = current(); lost.code = 401
        await expect(.signedOut, [current(), page(1, [], total: 0), lost])
        XCTAssertTrue(Failure.differentAccount.invalidatesHistory); XCTAssertTrue(Failure.signedOut.invalidatesHistory)
    }

    func testTransientResponsesAndChangedOrIncompletePagesNeverReturnPartialRows() async {
        var redirect = current(); redirect.code = 302
        await expect(.unavailable, [redirect])
        var foreign = current(); foreign.responseURL = URL(string: "https://elsewhere.invalid/")
        await expect(.unavailable, [foreign])
        var missing = row(5); missing.removeValue(forKey: "user")
        await expect(.invalidResponse, [current(), page(1, [missing], total: 1)])
        await expect(.invalidResponse, [Reply(path: "/venue-api/user/current", data: [:])])
        await expect(.invalidResponse, [current(), Reply(path: "/venue-api/boothReservation/my?current=1&pageSize=30",
                                                        data: ["list": ["unrecognized"], "total": 1])])
        await expect(.invalidResponse, [current(), page(1, [row(1)], total: 40)])
        let full = (1...30).map { row($0) }
        await expect(.invalidResponse, [current(), page(1, full, total: 31), page(2, [row(1)], total: 31)])
        await expect(.invalidResponse, [current(), page(1, full, total: 31), page(2, [row(31)], total: 32)])
        XCTAssertFalse(Failure.invalidResponse.invalidatesHistory); XCTAssertFalse(Failure.unavailable.invalidatesHistory)
    }
}
