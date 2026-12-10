import XCTest
@testable import SZUReservationAssistant

final class CommunitySlotSelectionTests: XCTestCase {
    func testStatusMappingAndRoomBookingEligibility() {
        let now = Date(timeIntervalSince1970: 1000)
        var venue = CommunityVenue(id: 1, name: "测试", campus: "粤海", community: "时光", typeName: "网络面试间", isOpen: true)
        func slot(_ code: Int, wait: TimeInterval = 7200, index: Int = 19) -> CommunityVenueSlot {
            .init(index: index, label: "09:20–09:50", status: .init(schoolValue: code), startsAt: now.addingTimeInterval(wait))
        }
        XCTAssertEqual([1, 0, -1, 2].map(CommunitySlotStatus.init(schoolValue:)), [.available, .reserved, .locked, .unavailable])
        XCTAssertTrue(slot(1).canBook(for: venue, at: now))
        XCTAssertFalse(slot(1, wait: 7199).canBook(for: venue, at: now))
        XCTAssertFalse(slot(1, index: 48).canBook(for: venue, at: now))
        for code in [0, -1, 2] { XCTAssertFalse(slot(code).canBook(for: venue, at: now)) }
        venue = .init(id: 1, name: "测试", campus: "粤海", community: "时光", typeName: "共享琴房", isOpen: false)
        XCTAssertFalse(slot(1).canBook(for: venue, at: now))
    }

    func testOffsetTimeRetainsOfficialIndexAndDay() throws {
        let venue = CommunityVenue(id: 7, name: "测试", campus: "粤海", community: "时光", typeName: "网络面试间", isOpen: true,
                                   openingMask: (1 << 19) | (1 << 22), advanceDays: 3, offsetMinutes: -10)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-09T20:00:00Z"))
        var flags = Array(repeating: 0, count: 48)
        flags[19] = 1
        flags[22] = -1
        let bytes = try JSONSerialization.data(withJSONObject: ["status": 200, "data": [["date": "2026-12-10", "times": flags]]])
        let day = try XCTUnwrap(CommunityVenueService.decodeDays(bytes, for: venue, now: now).first)
        XCTAssertEqual(day.date, "2026-12-10")
        XCTAssertEqual(day.slots.map(\.index), [19, 22])
        XCTAssertEqual(day.slots.map(\.status), [.available, .locked])
        XCTAssertEqual(day.slots.map(\.label), ["09:20–09:50", "10:50–11:20"])
    }

    #if DEBUG
    func testIsolatedPreviewUsesDatedSelectableAndUnavailableSlots() throws {
        let venue = try XCTUnwrap(CommunitySpaceDemo.venues.first)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-10T15:59:55Z"))
        let dates = CommunitySpaceDemo.days(for: venue, now: now)
        XCTAssertEqual(dates.map(\.date), ["2026-12-10", "2026-12-11", "2026-12-12"])
        let next = dates[1]
        XCTAssertEqual(Set(next.slots.map(\.status)), [.available, .reserved, .locked])
        XCTAssertTrue(next.slots.contains { $0.canBook(for: venue, at: now) })
        XCTAssertEqual(CommunityScheduleClock.dateLabel(next.date, now: now), "明天 12/11")
    }
    #endif
}
