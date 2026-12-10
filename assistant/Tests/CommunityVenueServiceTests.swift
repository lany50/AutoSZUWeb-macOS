import XCTest
@testable import SZUReservationAssistant

final class CommunityVenueServiceTests: XCTestCase {
    private func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    private func venue(type: String, mask: Int64, offset: Int = 0, isOpen: Bool = true,
                       campus: String = "粤海", community: String = "时光") throws -> CommunityVenue {
        let row: [String: Any] = [
            "id": 23, "campus": campus, "community": community, "name": type + "1",
            "status": isOpen,
            "type": ["name": type, "availableTimePeriod": mask,
                     "lastReservationDayBeforeAppointment": 3, "timeOffsetMinutes": offset] as [String: Any]
        ]
        let data = try json(["status": 200, "data": ["total": 1, "list": [row]]])
        return try XCTUnwrap(CommunityVenueService.decodeDirectory(data).first)
    }

    private func timestamp(_ text: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: text))
    }

    private func day(_ date: String, statuses: [Int: Int], offset: Int = 0) -> [String: Any] {
        var times = [Int](repeating: 0, count: 48)
        for (index, value) in statuses { times[index] = value }
        return ["date": date, "times": times, "timeOffsetMinutes": offset]
    }

    func testLiveDirectoryUsesTheSchoolIdentifierAndOpenStatus() throws {
        let closed = try venue(type: "共享会议室", mask: 1 << 22, isOpen: false)
        XCTAssertEqual(closed.id, 23)
        XCTAssertFalse(closed.isOpen)
        XCTAssertTrue(try venue(type: "共享会议室", mask: 1 << 22).isOpen)
    }

    func testAdditionalSchoolFacilitiesRemainSearchableWithoutAClientUpdate() throws {
        // A synthetic future item that does not occur in the built-in snapshot.
        let fixture = try venue(type: "排练室", mask: 1 << 22, campus: "测试校区", community: "示例")
        let row = CommunityDirectoryRow(fixture)
        XCTAssertEqual(row.group.campus, "测试校区")
        XCTAssertEqual(row.group.community, "示例社区")
        let hits = CommunityDirectoryRow.results(in: [row], community: "示例社区", kind: "排练室", query: "校区 排练")
        XCTAssertEqual(hits.map(\.id), [23])
        XCTAssertNotNil(hits.first?.venue)
    }

    func testServiceRejectsAuthenticationFailureOrAnHTMLResponseAsAvailability() throws {
        let unavailable = try json(["status": 401, "data": NSNull()])
        let html = Data("<html><title>Login</title></html>".utf8)
        let space = try venue(type: "共享会议室", mask: 1 << 16)
        for data in [unavailable, html] {
            XCTAssertThrowsError(try CommunityVenueService.decodeDirectory(data))
            XCTAssertThrowsError(try CommunityVenueService.decodeDays(data, for: space, now: Date(timeIntervalSince1970: 0)))
        }
    }

    func testIncompleteAvailabilityDaysAreNotShownAsFree() throws {
        let space = try venue(type: "共享琴房", mask: 1 << 16)
        let now = try timestamp("2026-12-09T23:45:00Z")
        let shortDay: [String: Any] = ["date": "2026-12-10", "times": [1], "timeOffsetMinutes": 0]
        let repeated = day("2026-12-10", statuses: [16: 1])
        for rows in [[shortDay], [repeated, repeated]] {
            let bytes = try json(["status": 200, "data": rows])
            XCTAssertThrowsError(try CommunityVenueService.decodeDays(bytes, for: space, now: now))
        }
    }

    func testHalfHourMaskShanghaiDateWindowAndAvailabilityFlags() throws {
        // 00:00, 08:00, 08:30, 09:00 and 20:00. Including bit 40 catches 32-bit truncation.
        let mask: Int64 = [0, 16, 17, 18, 40].reduce(0) { $0 | (1 << $1) }
        let space = try venue(type: "共享琴房", mask: mask)
        // The UTC date is still December 9. Shanghai is already December 10 at 07:45.
        let now = try timestamp("2026-12-09T23:45:00Z")
        let statuses = [0: 1, 15: 1, 16: 1, 17: 0, 18: -1, 40: 2]
        let rows = ["2026-12-09", "2026-12-10", "2026-12-11", "2026-12-12", "2026-12-13"].map {
            day($0, statuses: statuses)
        }
        let data = try json(["status": 200, "data": rows])
        let days = try CommunityVenueService.decodeDays(data, for: space, now: now)
        XCTAssertEqual(days.map(\.date), ["2026-12-10", "2026-12-11", "2026-12-12"])
        let today = try XCTUnwrap(days.first)
        XCTAssertEqual(today.slots.map(\.label), ["08:00–08:30", "08:30–09:00", "09:00–09:30", "20:00–20:30"])
        XCTAssertEqual(today.slots.map(\.isFree), [true, false, false, false])
        XCTAssertEqual(days.dropFirst().first?.slots.first?.label, "00:00–00:30")
    }

    func testInterviewRequiresTwoHoursNoticeAndUsesTheDateRowsOffset() throws {
        // Seven AM in Shanghai. 09:00 shifted by -10 is too early; the 09:30 slot starts at 09:20.
        let now = try timestamp("2026-12-09T23:00:00Z")
        let mask: Int64 = (1 << 18) | (1 << 19)
        let interview = try venue(type: "网络面试间", mask: mask)
        let music = try venue(type: "共享琴房", mask: mask)
        let data = try json(["status": 200, "data": [day("2026-12-10", statuses: [18: 1, 19: 1], offset: -10)]])
        let interviewDay = try XCTUnwrap(CommunityVenueService.decodeDays(data, for: interview, now: now).first)
        let musicDay = try XCTUnwrap(CommunityVenueService.decodeDays(data, for: music, now: now).first)
        XCTAssertEqual(interviewDay.slots.map(\.label), ["09:20–09:50"])
        XCTAssertEqual(musicDay.slots.map(\.label), ["08:50–09:20", "09:20–09:50"])
    }

    func testOfficialWindowAcceptsEachDestinationOnTheStudentAffairsHost() {
        let destinations: [CommunityPortalDestination] = [.list, .history, .venue(12)]
        let urls = destinations.map(\.url)
        XCTAssertEqual(Set(urls).count, 3)
        for url in urls {
            XCTAssertEqual(url.scheme, "http")
            XCTAssertEqual(url.host, "swzx.szu.edu.cn")
            XCTAssertTrue(CommunityPortalPolicy.permits(url))
        }
        XCTAssertEqual(CommunityPortalDestination.list.url.fragment, "/pages/booth/szu-booth-list")
        XCTAssertEqual(CommunityPortalDestination.venue(12).url.fragment, "/pages/booth/szu-booth-rule?id=12")
    }

    func testOfficialWindowRejectsUnrelatedDestinationsAndAmbiguousOrigins() throws {
        XCTAssertTrue(CommunityPortalPolicy.permits(try XCTUnwrap(URL(string: "https://authserver.szu.edu.cn:443/authserver/login"))))
        XCTAssertTrue(CommunityPortalPolicy.permits(try XCTUnwrap(URL(string: "https://swzx.szu.edu.cn/"))))
        for address in [
            "https://example.invalid/",
            "http://swzx.szu.edu.cn.example.invalid/",
            "http://swzx.szu.edu.cn:8088/",
            "http://user@swzx.szu.edu.cn/",
            "http://authserver.szu.edu.cn/authserver/login",
            "file:///Users/example/fixture.html"
        ] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertFalse(CommunityPortalPolicy.permits(url), address)
        }
    }
}
